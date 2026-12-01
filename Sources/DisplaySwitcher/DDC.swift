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
}

/// How a display's input is switched. Gigabyte monitors ignore writes to VCP 0x60 but accept their
/// own vendor command (VCP 0xE0, sub-code 0x2D: 0 HDMI 1, 1 HDMI 2, 2 DP, 3 USB-C).
enum InputProtocol: String, Codable {
    case mccs
    case gigabyte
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

    /// All I2C traffic goes through one serial queue; monitors dislike interleaved transactions.
    static let queue = DispatchQueue(label: "ddc.io", qos: .userInitiated)

    private static let chip: UInt32 = 0x37
    private static let dataAddress: UInt32 = 0x51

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

    /// Blocking; call on `queue`.
    static func enumerate() -> [DDCDevice] {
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

    private func sendTwice(_ payload: [UInt8]) -> WriteResult {
        Self.sendTwice(send: { sendTimed(payload) }, pause: { usleep($0) })
    }

    /// Tests replace the I2C calls with these (a send of a payload, a read of a byte count).
    var testTransport: (send: ([UInt8]) -> SendResult, receive: (Int) -> ReceiveResult)?

    /// The port timed out since this scan found it (or since the last switch): reads skip it, since each costs
    /// seconds on the shared queue. A switch tries again; a new scan makes a new device.
    private var silent = false

    private func sendTimed(_ payload: [UInt8]) -> SendResult {
        let result = send(payload)
        if result == .timedOut { silent = true }
        return result
    }

    private func send(_ payload: [UInt8]) -> SendResult {
        if let testTransport { return testTransport.send(payload) }
        var packet = [UInt8(0x80 | payload.count)] + payload
        packet.append(Self.checksum(0x6E ^ UInt8(Self.dataAddress), packet))
        let start = Date()
        let result = IOAVServiceWriteI2C(service, Self.chip, Self.dataAddress, &packet, UInt32(packet.count))
        guard result != kIOReturnSuccess else { return .sent }
        let elapsed = Date().timeIntervalSince(start)
        Self.log.error("I2C write failed on \(self.port, privacy: .public) after \(elapsed, format: .fixed(precision: 2), privacy: .public)s: 0x\(String(UInt32(bitPattern: result), radix: 16), privacy: .public)")
        return elapsed >= Self.timeoutThreshold ? .timedOut : .failed
    }

    /// A read that fails only after `timeoutThreshold` timed out like a write does: the monitor stopped answering.
    private func receive(_ count: Int) -> ReceiveResult {
        let result = receiveI2C(count)
        if case .timedOut = result { silent = true }
        return result
    }

    private func receiveI2C(_ count: Int) -> ReceiveResult {
        if let testTransport { return testTransport.receive(count) }
        var reply = [UInt8](repeating: 0, count: count)
        let start = Date()
        guard IOAVServiceReadI2C(service, Self.chip, Self.dataAddress, &reply, UInt32(count)) == kIOReturnSuccess else {
            let elapsed = Date().timeIntervalSince(start)
            Self.log.error("I2C read failed on \(self.port, privacy: .public) after \(elapsed, format: .fixed(precision: 2), privacy: .public)s")
            return elapsed >= Self.timeoutThreshold ? .timedOut : .failed
        }
        return .reply(reply)
    }

    /// Blocking; call on `DDCDevice.queue`.
    func read(_ code: UInt8, subCode: UInt8? = nil, attempts: Int = 4) -> DDCReadResult {
        guard !silent else { return .failed }
        let (result, sawNull) = Self.readVCP(code, subCode: subCode, attempts: attempts, send: sendTimed,
                                             receive: receive, pause: { usleep($0) })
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
    func write(_ code: UInt8, value: UInt16) -> WriteResult {
        let payload: [UInt8] = [0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]
        return sendTwice(payload)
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
        }
    }

    /// Reads the MCCS capabilities string (blocking).
    func capabilities() -> String? {
        guard !silent else { return nil }
        return Self.readCapabilities(send: sendTimed, receive: receive, pause: { usleep($0) })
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

    static func defaults(for proto: InputProtocol) -> [InputLabel] {
        switch proto {
        case .mccs: return common.map { InputLabel(code: $0, name: name($0)) }
        case .gigabyte: return gigabyte.keys.sorted().map { InputLabel(code: $0, name: gigabyte[$0]!) }
        }
    }

    static func name(_ code: UInt16, protocol proto: InputProtocol = .mccs) -> String {
        switch proto {
        case .mccs: return standard[code] ?? String(localized: "Input \(String(format: "0x%02X", code))")
        case .gigabyte: return gigabyte[code] ?? String(localized: "Input \(code)")
        }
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
    func scan() -> DisplayScan {
        let devices = DDCDevice.enumerate()
        return DisplayScan(devices: devices, inventory: .current(ddcCount: devices.count))
    }
}
