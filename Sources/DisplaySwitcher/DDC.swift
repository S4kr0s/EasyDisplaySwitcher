import EasyKit
import Foundation
import IOKit
import os

// Private IOKit symbols used for I2C on Apple Silicon (same approach as MonitorControl / m1ddc).
@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C")
private func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn

enum VCP {
    static let inputSource: UInt8 = 0x60
    /// Gigabyte/Realtek vendor extension: Set/Get VCP 0xE0 with a sub-code byte.
    static let gigabyteVendor: UInt8 = 0xE0
    static let gigabyteSource: UInt8 = 0x2D
    /// LG's input select, sent from the alternate source address (`DDCDevice.lgDataAddress`).
    static let lgInput: UInt8 = 0xF4
}

/// How a display's input is switched. Gigabyte monitors ignore writes to VCP 0x60 but accept their
/// own vendor command (VCP 0xE0, sub-code 0x2D: 0 HDMI 1, 1 HDMI 2, 2 DP, 3 USB-C).
/// Many newer LG monitors also ignore VCP 0x60 and switch only on VCP 0xF4 from source address 0x50 (m1ddc's
/// `input-alt`). Their input can't be read back: an LG HDR 4K (GSM 30544) on DisplayPort and on HDMI 2 gave no
/// reply to VCP 0xF4 from 0x50, a fixed 0x06 for VCP 0xF4 from 0x51 and a fixed 0x00 for VCP 0x60 (ddcutil issue
/// #404 reports the same fixed 0x06 on another LG). So the method can't be detected either: the user picks it in
/// Settings.
enum InputProtocol: String, Codable {
    case mccs
    case gigabyte
    case lg

    /// False when a read that brings no input is the normal case, not a fault: the menu and the switch report
    /// don't warn about it.
    var reportsInput: Bool { self != .lg }

    /// The protocol a monitor uses: the user's pick for its port key, else for its model key, else `detected`. A
    /// detected Gigabyte protocol stays, and Gigabyte is never a pick: it is the only one such a monitor takes.
    static func resolved(detected: InputProtocol, baseKey: String, port: String,
                         chosen: [String: InputProtocol]) -> InputProtocol {
        guard detected != .gigabyte,
              let pick = chosen[DisplayKeys.qualified(baseKey, port: port)] ?? chosen[baseKey],
              pick != .gigabyte else { return detected }
        return pick
    }
}

enum DDCReadResult {
    case value(current: UInt16, max: UInt16)
    /// Monitor answered with a DDC "null message": it's on the bus but refuses (usually DDC/CI disabled in the OSD).
    case refused
    case failed
}

/// One external display reachable over DDC/CI.
final class DDCDevice: DisplayDevice, @unchecked Sendable {
    let baseKey: String      // identity from the EDID (vendor-product-serial)

    /// vendor-product-serial. "@dispextN" marks a port in a twin's key (`DisplayKeys`): a serial that ends like one
    /// gets "_" for its "@", so a plain key never reads as, or collides with, a port-qualified one. Any other serial
    /// is kept as it is, so saved settings still find the monitor.
    static func baseKey(vendor: String, model: String, serial: String) -> String {
        let key = "\(vendor.isEmpty ? "?" : vendor)-\(model)-\(serial)"
        guard let (base, port) = DisplayKeys.split(key) else { return key }
        return "\(base)_\(port)"
    }
    let productName: String
    let port: String         // e.g. "dispext0"
    let vendor: String
    private(set) var inputProtocol: InputProtocol = .mccs
    private let service: CFTypeRef

    /// Detected protocols by display key; only touched on `queue`.
    private static var detectedProtocols: [String: InputProtocol] = [:]
    /// Models whose LG input read got no valid reply (see `readInput`); only touched on `queue`.
    private static var unansweredLGReads: Set<String> = []

    /// All I2C traffic goes through one serial queue; monitors dislike interleaved transactions.
    static let queue = DispatchQueue(label: "ddc.io", qos: .userInitiated)

    private static let chip: UInt32 = 0x37
    static let dataAddress: UInt32 = 0x51
    /// The alternate source address LG's input command needs; LG drops it from 0x51.
    static let lgDataAddress: UInt32 = 0x50

    /// EasyKit's diagnostics log (subsystem = bundle ID), so Copy Diagnostics includes these lines.
    static var log: Logger { Diagnostics.logger }

    init(key: String, productName: String, port: String, vendor: String, service: CFTypeRef) {
        self.baseKey = key
        self.productName = productName
        self.port = port
        self.vendor = vendor
        self.service = service
    }

    // MARK: Enumeration

    /// Blocking; call on `queue`. `chosen`: protocols the user picked, by display key (`<base>@<port>` or `<base>`).
    static func enumerate(chosen: [String: InputProtocol] = [:]) -> [DDCDevice] {
        let attributes = framebufferAttributes()
        var devices: [DDCDevice] = []
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard location == "External",
                  let port = dispextName(inPathOf: entry),
                  let av = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() else { continue }
            let product = attributes[port]
            let name = product?["ProductName"] as? String ?? String(localized: "Display (\(port))")
            let vendor = product?["ManufacturerID"] as? String ?? ""
            let key: String
            if let product {
                let model = product["ProductID"].map { "\($0)" } ?? "?"
                let serial = (product["AlphanumericSerialNumber"] as? String) ?? product["SerialNumber"].map { "\($0)" } ?? "?"
                key = Self.baseKey(vendor: vendor, model: model, serial: serial)
            } else {
                key = "port-\(port)"
            }
            let device = DDCDevice(key: key, productName: name, port: port, vendor: vendor, service: av)
            device.detectProtocol()
            device.apply(chosen: chosen)
            devices.append(device)
        }
        return devices.sorted { $0.port < $1.port }
    }

    /// Maps "dispextN" -> ProductAttributes of the framebuffer driving that port.
    private static func framebufferAttributes() -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let attrs = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                  let product = attrs["ProductAttributes"] as? [String: Any] else { continue }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(parent) }
            var name = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(parent, &name)
            result[String(cString: name)] = product
        }
        return result
    }

    private static func dispextName(inPathOf entry: io_registry_entry_t) -> String? {
        var path = [CChar](repeating: 0, count: 1024)
        guard IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS else { return nil }
        let string = String(cString: path)
        guard let range = string.range(of: #"dispext\d+(?=:)"#, options: .regularExpression) else { return nil }
        return String(string[range])
    }

    private func detectProtocol() {
        if let known = Self.detectedProtocols[baseKey] { inputProtocol = known; return }
        guard vendor == "GBT" else { inputProtocol = .mccs; return }
        // Only cache a positive answer: a failed probe may just be a busy bus.
        if case .value = read(VCP.gigabyteVendor, subCode: VCP.gigabyteSource) {
            inputProtocol = .gigabyte
            Self.detectedProtocols[baseKey] = .gigabyte
        }
    }

    /// The user's pick for this monitor, if any (see `InputProtocol.resolved`).
    func apply(chosen: [String: InputProtocol]) {
        inputProtocol = InputProtocol.resolved(detected: inputProtocol, baseKey: baseKey, port: port, chosen: chosen)
    }

    // MARK: DDC/CI

    private static func checksum(_ initial: UInt8, _ bytes: some Sequence<UInt8>) -> UInt8 {
        bytes.reduce(initial, ^)
    }

    enum SendResult { case sent, failed, timedOut }
    enum ReceiveResult { case reply([UInt8]), failed, timedOut }

    /// A write that fails only after this long hit the I2C timeout: nothing answers on this port (a dead or
    /// sleeping monitor). Each such write takes seconds, so callers give up instead of retrying.
    static let timeoutThreshold: TimeInterval = 0.5

    /// Sends a set command twice, since a dropped packet is silent and VCP sets are idempotent. A timed-out first
    /// send isn't repeated.
    static func sendTwice(send: () -> SendResult, pause: (UInt32) -> Void) -> WriteResult {
        let first = send()
        if first == .timedOut { return .failed }
        pause(50_000)
        switch (first, send()) {
        case (_, .sent): return .sent
        case (.sent, .timedOut): return .sentThenSilent
        case (.sent, _): return .sent
        default: return .failed
        }
    }

    private func sendTwice(_ payload: [UInt8], address: UInt32 = DDCDevice.dataAddress) -> WriteResult {
        Self.sendTwice(send: { sendTimed(payload, address: address) }, pause: { usleep($0) })
    }

    /// Tests replace the I2C calls with these (a send of a payload, a read of a byte count, each with the I2C data
    /// address it goes to).
    var testTransport: (send: ([UInt8], UInt32) -> SendResult, receive: (Int, UInt32) -> ReceiveResult)?

    /// The port timed out since this scan found it (or since the last switch): reads skip it, since each costs
    /// seconds on the shared queue. A switch tries again; a new scan makes a new device.
    private var silent = false

    private func sendTimed(_ payload: [UInt8], address: UInt32) -> SendResult {
        let result = send(payload, address: address)
        if result == .timedOut { silent = true }
        return result
    }

    /// The bytes on the wire for `payload` from source `address`: length, payload, then a checksum over the
    /// destination (0x6E), the source and every byte before it.
    static func packet(_ payload: [UInt8], address: UInt32) -> [UInt8] {
        var packet = [UInt8(0x80 | payload.count)] + payload
        packet.append(checksum(0x6E ^ UInt8(address), packet))
        return packet
    }

    private func send(_ payload: [UInt8], address: UInt32) -> SendResult {
        if let testTransport { return testTransport.send(payload, address) }
        var packet = Self.packet(payload, address: address)
        let start = Date()
        let result = IOAVServiceWriteI2C(service, Self.chip, address, &packet, UInt32(packet.count))
        guard result != kIOReturnSuccess else { return .sent }
        let elapsed = Date().timeIntervalSince(start)
        Self.log.error("I2C write failed on \(self.port, privacy: .public) after \(elapsed, format: .fixed(precision: 2), privacy: .public)s: 0x\(String(UInt32(bitPattern: result), radix: 16), privacy: .public)")
        return elapsed >= Self.timeoutThreshold ? .timedOut : .failed
    }

    /// A read that fails only after `timeoutThreshold` timed out like a write does: the monitor stopped answering.
    private func receive(_ count: Int, address: UInt32) -> ReceiveResult {
        let result = receiveI2C(count, address: address)
        if case .timedOut = result { silent = true }
        return result
    }

    private func receiveI2C(_ count: Int, address: UInt32) -> ReceiveResult {
        if let testTransport { return testTransport.receive(count, address) }
        var reply = [UInt8](repeating: 0, count: count)
        let start = Date()
        guard IOAVServiceReadI2C(service, Self.chip, address, &reply, UInt32(count)) == kIOReturnSuccess else {
            let elapsed = Date().timeIntervalSince(start)
            Self.log.error("I2C read failed on \(self.port, privacy: .public) after \(elapsed, format: .fixed(precision: 2), privacy: .public)s")
            return elapsed >= Self.timeoutThreshold ? .timedOut : .failed
        }
        return .reply(reply)
    }

    /// Blocking; call on `DDCDevice.queue`.
    func read(_ code: UInt8, subCode: UInt8? = nil, attempts: Int = 4,
              address: UInt32 = DDCDevice.dataAddress) -> DDCReadResult {
        guard !silent else { return .failed }
        let (result, sawNull) = Self.readVCP(code, subCode: subCode, attempts: attempts,
                                             send: { self.sendTimed($0, address: address) },
                                             receive: { self.receive($0, address: address) }, pause: { usleep($0) })
        if case .value = result { return result }
        Self.log.notice("VCP 0x\(String(code, radix: 16), privacy: .public) read on \(self.port, privacy: .public): \(sawNull ? "refused (null message)" : "no valid reply", privacy: .public)")
        return result
    }
    /// The VCP read loop, apart from the I2C calls so tests can drive it. Retries dropped or garbled replies;
    /// gives up at once on a timeout (a write's or a read's), since each one costs seconds on the shared queue.
    static func readVCP(_ code: UInt8, subCode: UInt8?, attempts: Int, send: ([UInt8]) -> SendResult,
                        receive: (Int) -> ReceiveResult, pause: (UInt32) -> Void) -> (DDCReadResult, sawNull: Bool) {
        var sawNull = false
        for _ in 0..<attempts {
            switch send([0x01, code] + (subCode.map { [$0] } ?? [])) {
            case .sent: break
            case .failed: pause(30_000); continue
            // A null message seen before still says the monitor refuses: keep that over "no reply".
            case .timedOut: return (sawNull ? .refused : .failed, sawNull)
            }
            pause(45_000)
            let r: [UInt8]
            switch receive(12) {
            case .reply(let reply): r = reply
            case .failed: pause(30_000); continue
            case .timedOut: return (sawNull ? .refused : .failed, sawNull)
            }
            if r[1] == 0x80 && r[2] == checksum(0x50, r[0..<2]) { sawNull = true; pause(40_000); continue }
            if r[1] == 0x88, r[2] == 0x02, r[3] == 0x00, r[4] == code, subCode == nil || r[5] == subCode,
               checksum(0x50, r[0..<10]) == r[10] {
                return (.value(current: UInt16(r[8]) << 8 | UInt16(r[9]), max: UInt16(r[6]) << 8 | UInt16(r[7])), sawNull)
            }
            pause(40_000)
        }
        return (sawNull ? .refused : .failed, sawNull)
    }

    /// Blocking; call on `DDCDevice.queue`. Writes are sent twice since a dropped packet is silent
    /// and VCP sets are idempotent.
    @discardableResult
    func write(_ code: UInt8, value: UInt16, address: UInt32 = DDCDevice.dataAddress) -> WriteResult {
        let payload: [UInt8] = [0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]
        return sendTwice(payload, address: address)
    }

    /// Current input code in this display's protocol (blocking).
    func readInput() -> DDCReadResult {
        switch inputProtocol {
        case .mccs:
            let result = read(VCP.inputSource)
            if case .value(let current, let max) = result { return .value(current: current & 0xFF, max: max) }
            return result
        case .gigabyte:
            return read(VCP.gigabyteVendor, subCode: VCP.gigabyteSource)
        case .lg:
            // The LG this was written for doesn't answer here (see `InputProtocol`); a model that does gets its
            // switches confirmed. A model that gave no valid reply isn't asked again until the next launch: each
            // read holds the shared queue about 200 ms and logs a line, at every scan and switch.
            guard !Self.unansweredLGReads.contains(baseKey) else { return .failed }
            let result = read(VCP.lgInput, attempts: 2, address: Self.lgDataAddress)
            if case .value(let current, let max) = result { return .value(current: current & 0xFF, max: max) }
            // A timeout (the monitor left this Mac) says nothing about the model: only a reply that wasn't one does.
            if !silent { Self.unansweredLGReads.insert(baseKey) }
            return result
        }
    }

    /// Switches input using this display's protocol (blocking).
    @discardableResult
    func writeInput(_ code: UInt16) -> WriteResult {
        silent = false
        switch inputProtocol {
        case .mccs:
            return write(VCP.inputSource, value: code)
        case .gigabyte:
            let payload: [UInt8] = [0x03, VCP.gigabyteVendor, VCP.gigabyteSource, 0x00, UInt8(code & 0xFF)]
            return sendTwice(payload)
        case .lg:
            return write(VCP.lgInput, value: code, address: Self.lgDataAddress)
        }
    }

    /// Reads the MCCS capabilities string (blocking).
    func capabilities() -> String? {
        guard !silent else { return nil }
        return Self.readCapabilities(send: { self.sendTimed($0, address: Self.dataAddress) },
                                     receive: { self.receive($0, address: Self.dataAddress) }, pause: { usleep($0) })
    }

    /// The capabilities read loop, apart from the I2C calls so tests can drive it. A timeout ends it at once (each
    /// costs seconds on the shared queue), but keeps the chunks already read: they may hold the input list.
    static func readCapabilities(send: ([UInt8]) -> SendResult, receive: (Int) -> ReceiveResult,
                                 pause: (UInt32) -> Void) -> String? {
        var bytes: [UInt8] = []
        var offset = 0
        var failures = 0
        reading: while failures < 4, offset < 4096 {
            switch send([0xF3, UInt8(offset >> 8), UInt8(offset & 0xFF)]) {
            case .sent: break
            case .failed: failures += 1; continue
            case .timedOut: break reading
            }
            pause(60_000)
            let r: [UInt8]
            switch receive(38) {
            case .reply(let reply): r = reply
            case .failed: failures += 1; continue
            case .timedOut: break reading
            }
            let length = Int(r[1] & 0x7F)
            guard r[2] == 0xE3, length >= 3, length <= 35,
                  checksum(0x50, r[0..<(2 + length)]) == r[2 + length],
                  Int(r[3]) << 8 | Int(r[4]) == offset else { failures += 1; pause(50_000); continue }
            if length == 3 { break }
            bytes += r[5..<(2 + length)]
            offset += length - 3
            failures = 0
        }
        guard !bytes.isEmpty else { return nil }
        return String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self)
    }

    /// Input codes listed under `60(...)` in a capabilities string.
    static func inputCodes(fromCapabilities caps: String) -> [UInt16] {
        guard let start = caps.range(of: "60(") else { return [] }
        let rest = caps[start.upperBound...]
        guard let end = rest.firstIndex(of: ")") else { return [] }
        return rest[..<end].split(separator: " ").compactMap { UInt16($0, radix: 16) }
    }
}

enum InputNames {
    static let standard: [UInt16: String] = [
        0x01: "VGA 1", 0x02: "VGA 2", 0x03: "DVI 1", 0x04: "DVI 2",
        // Port names are the same in German except these two (saved as the label when an input is added).
        0x05: String(localized: "Composite \(1)"), 0x06: String(localized: "Composite \(2)"),
        0x07: "S-Video 1", 0x08: "S-Video 2",
        0x0C: String(localized: "Component \(1)"), 0x0D: String(localized: "Component \(2)"),
        0x0E: String(localized: "Component \(3)"),
        0x0F: "DisplayPort 1", 0x10: "DisplayPort 2", 0x11: "HDMI 1", 0x12: "HDMI 2", 0x13: "HDMI 3",
        0x1B: "USB-C",
    ]
    /// Inputs offered by default for every display (users hide what they don't have).
    static let common: [UInt16] = [0x0F, 0x10, 0x11, 0x12, 0x13, 0x1B]

    static let gigabyte: [UInt16: String] = [0: "HDMI 1", 1: "HDMI 2", 2: "DisplayPort", 3: "USB-C"]

    /// LG's VCP 0xF4 values (m1ddc's `input-alt`). Which one a USB-C port takes varies by model: 0xD1 on some,
    /// 0xD2 on others.
    static let lg: [UInt16: String] = [0x90: "HDMI 1", 0x91: "HDMI 2", 0xD0: "DisplayPort 1",
                                       0xD1: "DisplayPort 2 / USB-C", 0xD2: "USB-C"]
    /// Standard MCCS code -> LG value, for the ports that map one to one. USB-C doesn't: it is 0xD1 or 0xD2.
    static let lgForMCCS: [UInt16: UInt16] = [0x0F: 0xD0, 0x10: 0xD1, 0x11: 0x90, 0x12: 0x91]

    /// The input names a protocol knows, by code.
    static func table(for proto: InputProtocol) -> [UInt16: String] {
        switch proto {
        case .mccs: return standard
        case .gigabyte: return gigabyte
        case .lg: return lg
        }
    }

    /// The same port's code in another protocol, or nil when there is no clear one.
    static func translate(_ code: UInt16, from old: InputProtocol, to new: InputProtocol) -> UInt16? {
        if old == new { return code }
        switch (old, new) {
        case (.mccs, .gigabyte): return gigabyteValue(forMCCS: code)
        case (.mccs, .lg): return lgForMCCS[code]
        case (.lg, .mccs): return lgForMCCS.first { $0.value == code }?.key
        default: return nil
        }
    }

    static func defaults(for proto: InputProtocol) -> [InputLabel] {
        // The standard table lists every MCCS code; only the common digital ones are offered.
        let codes = proto == .mccs ? common : table(for: proto).keys.sorted()
        return codes.map { InputLabel(code: $0, name: name($0, protocol: proto)) }
    }

    static func name(_ code: UInt16, protocol proto: InputProtocol = .mccs) -> String {
        if let known = table(for: proto)[code] { return known }
        return proto == .gigabyte ? String(localized: "Input \(code)")
                                  : String(localized: "Input \(String(format: "0x%02X", code))")
    }

    /// Best-effort translation of an MCCS input code to the Gigabyte vendor value (for migrating presets).
    static func gigabyteValue(forMCCS code: UInt16) -> UInt16? {
        [0x11: 0, 0x12: 1, 0x0F: 2, 0x10: 2, 0x1B: 3][code]
    }

    static func hex(_ code: UInt16, protocol proto: InputProtocol = .mccs) -> String {
        proto == .gigabyte ? "GB \(code)" : String(format: "0x%02X", code)
    }
}

/// The real displays: DDC/CI devices on the Apple Silicon display path plus what Core Graphics sees.
struct LiveDisplaySource: DisplaySource {
    func scan(chosen: [String: InputProtocol]) -> DisplayScan {
        let devices = DDCDevice.enumerate(chosen: chosen)
        return DisplayScan(devices: devices, inventory: .current(ddcCount: devices.count))
    }
}
