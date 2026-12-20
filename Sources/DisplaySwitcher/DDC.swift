import EasyKit
import Foundation
import IOKit
import os

@_silgen_name("IOAVServiceCreateWithService") private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C") private func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C") private func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn

enum VCP { static let inputSource: UInt8 = 0x60, gigabyteVendor: UInt8 = 0xE0, gigabyteSource: UInt8 = 0x2D, lgInput: UInt8 = 0xF4 }

/// Gigabyte monitors switch only on VCP 0xE0 sub 0x2D (detected). Many newer LG monitors switch only on VCP 0xF4 sent
/// from source address 0x50 (m1ddc's `input-alt`) and can't report their input, so that method is picked in Settings.
enum InputProtocol: String, Codable {
    case mccs, gigabyte, lg
    /// False when a read that brings no input is normal: the menu and the switch report don't warn about it.
    var reportsInput: Bool { self != .lg }
    /// The user's pick for the port key, else for the model key, else `detected`. A detected Gigabyte protocol stays.
    static func resolved(detected: InputProtocol, baseKey: String, port: String, chosen: [String: InputProtocol]) -> InputProtocol {
        guard detected != .gigabyte, let pick = chosen[DisplayKeys.qualified(baseKey, port: port)] ?? chosen[baseKey], pick != .gigabyte else { return detected }
        return pick
    }
}
enum DDCReadResult { case value(current: UInt16, max: UInt16), refused, failed }

final class DDCDevice: DisplayDevice, @unchecked Sendable {
    let baseKey, productName, port, vendor: String
    private(set) var inputProtocol: InputProtocol = .mccs
    private let service: CFTypeRef, transaction = NSLock()
    private var silent = false, transport: Transport?

    static let queue = DispatchQueue(label: "ddc.io", qos: .userInitiated, autoreleaseFrequency: .workItem)
    static let timeoutThreshold: TimeInterval = 0.5
    static var log: Logger { Diagnostics.logger }
    static let dataAddress: UInt32 = 0x51, lgDataAddress: UInt32 = 0x50
    private static let chip: UInt32 = 0x37, portPattern = #/dispext[0-9]+(?=:)/#
    private static var detectedProtocols: [String: InputProtocol] = [:]
    /// Models whose LG input read got no valid reply: not asked again until the next launch (each costs ~200 ms).
    private static var unansweredLGReads: Set<String> = []

    /// Tests replace the I2C calls: a send of a payload and a read of a byte count, each with its data address.
    typealias Transport = (send: ([UInt8], UInt32) -> SendResult, receive: (Int, UInt32) -> ReceiveResult)
    enum SendResult { case sent, failed, timedOut }
    enum ReceiveResult { case reply([UInt8]), failed, timedOut }
    var testTransport: Transport? { get { transaction.withLock { transport } } set { transaction.withLock { transport = newValue } } }

    static func baseKey(vendor: String, model: String, serial: String) -> String {
        let key = "\(vendor.isEmpty ? "?" : vendor)-\(model)-\(serial)"
        return DisplayKeys.split(key).map { "\($0.base)_\($0.port)" } ?? key
    }

    init(key: String, productName: String, port: String, vendor: String, service: CFTypeRef) {
        self.baseKey = key; self.productName = productName; self.port = port; self.vendor = vendor; self.service = service
    }

    private static func forEachService(_ name: String, _ visit: (io_service_t) -> Void) {
        var it = io_iterator_t()
        guard let m = IOServiceMatching(name), IOServiceGetMatchingServices(kIOMainPortDefault, m, &it) == KERN_SUCCESS, it != 0 else { return }
        defer { IOObjectRelease(it) }
        while case let entry = IOIteratorNext(it), entry != 0 { defer { IOObjectRelease(entry) }; visit(entry) }
    }

    /// `chosen`: switching methods the user picked, by display key (see `Config.chosenProtocols`).
    static func enumerate(chosen: [String: InputProtocol] = [:]) -> [DDCDevice] {
        var attributes: [String: [String: Any]] = [:], devices: [DDCDevice] = []
        forEachService("IOMobileFramebufferShim") { entry in
            var parent: io_registry_entry_t = 0
            guard let attrs = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, nil, 0)?.takeRetainedValue() as? [String: Any],
                  let product = attrs["ProductAttributes"] as? [String: Any],
                  IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else { return }
            defer { IOObjectRelease(parent) }
            var name = [CChar](repeating: 0, count: MemoryLayout<io_name_t>.size)
            if IORegistryEntryGetName(parent, &name) == KERN_SUCCESS, name.contains(0) { attributes[String(cString: name)] = product }
        }
        forEachService("DCPAVServiceProxy") { entry in
            let loc = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, nil, 0)?.takeRetainedValue() as? String
            var path = [CChar](repeating: 0, count: MemoryLayout<io_string_t>.size)
            guard loc == "External", IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS, path.contains(0),
                  let port = String(cString: path).firstMatch(of: portPattern).map({ String($0.output) }),
                  !devices.contains(where: { $0.port == port }),
                  let av = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() else { return }
            let product = attributes[port], name = product?["ProductName"] as? String ?? String(localized: "Display (\(port))")
            let vendor = product?["ManufacturerID"] as? String ?? ""
            let key = product.map {
                let model = $0["ProductID"].map { "\($0)" } ?? "?"
                let serial = ($0["AlphanumericSerialNumber"] as? String) ?? $0["SerialNumber"].map { "\($0)" } ?? "?"
                return Self.baseKey(vendor: vendor, model: model, serial: serial)
            } ?? "port-\(port)"
            let device = DDCDevice(key: key, productName: name, port: port, vendor: vendor, service: av)
            device.detectProtocol(); device.apply(chosen: chosen); devices.append(device)
        }
        if detectedProtocols.count > 64 {
            let connected = Set(devices.map(\.baseKey)); detectedProtocols = detectedProtocols.filter { connected.contains($0.key) }
        }
        return devices.sorted { $0.port < $1.port }
    }

    private func detectProtocol() {
        if let known = Self.detectedProtocols[baseKey] { inputProtocol = known; return }
        guard vendor == "GBT" else { inputProtocol = .mccs; return }
        if case .value = read(VCP.gigabyteVendor, subCode: VCP.gigabyteSource) { inputProtocol = .gigabyte; Self.detectedProtocols[baseKey] = .gigabyte }
    }

    func apply(chosen: [String: InputProtocol]) {
        inputProtocol = InputProtocol.resolved(detected: inputProtocol, baseKey: baseKey, port: port, chosen: chosen)
    }

    private static func checksum(_ initial: UInt8, _ bytes: some Sequence<UInt8>) -> UInt8 { bytes.reduce(initial, ^) }

    static func sendTwice(send: () -> SendResult, pause: (UInt32) -> Void) -> WriteResult {
        let first = send(); if first == .timedOut { return .failed }
        pause(50_000)
        switch (first, send()) { case (_, .sent): return .sent; case (.sent, .timedOut): return .sentThenSilent; case (.sent, _): return .sent; default: return .failed }
    }

    private func transfer(_ op: String, _ perform: () -> IOReturn) -> SendResult {
        let start = DispatchTime.now(), status = perform(); guard status != kIOReturnSuccess else { return .sent }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        Self.log.error("I2C \(op, privacy: .public) failed on \(self.port, privacy: .public) after \(elapsed, format: .fixed(precision: 2), privacy: .public)s: 0x\(String(UInt32(bitPattern: status), radix: 16), privacy: .public)")
        return elapsed >= Self.timeoutThreshold ? .timedOut : .failed
    }

    /// The bytes on the wire: length, payload, then a checksum over the destination (0x6E), the source and the rest.
    static func packet(_ payload: [UInt8], address: UInt32) -> [UInt8] {
        let packet = [0x80 | UInt8(payload.count)] + payload; return packet + [checksum(0x6E ^ UInt8(address), packet)]
    }

    private func send(_ payload: [UInt8], address: UInt32 = DDCDevice.dataAddress) -> SendResult {
        guard payload.count <= 0x7F else { return .failed }
        let result = transport?.send(payload, address) ?? transfer("write") {
            var packet = Self.packet(payload, address: address)
            return IOAVServiceWriteI2C(service, Self.chip, address, &packet, UInt32(packet.count))
        }
        if result == .timedOut { silent = true }; return result
    }

    private func receive(_ count: Int, address: UInt32 = DDCDevice.dataAddress) -> ReceiveResult {
        if let r = transport?.receive(count, address) { if case .timedOut = r { silent = true }; return r }
        var reply = [UInt8](repeating: 0, count: count)
        switch transfer("read", { IOAVServiceReadI2C(service, Self.chip, address, &reply, UInt32(count)) }) {
        case .sent: return .reply(reply); case .timedOut: silent = true; return .timedOut; case .failed: return .failed
        }
    }

    private func read(_ code: UInt8, subCode: UInt8? = nil, attempts: Int = 4, address: UInt32 = DDCDevice.dataAddress) -> DDCReadResult {
        readReportingSilence(code, subCode: subCode, attempts: attempts, address: address).result
    }

    /// `silent`: the port timed out, so a failure says nothing about whether the monitor answers this command.
    private func readReportingSilence(_ code: UInt8, subCode: UInt8? = nil, attempts: Int = 4,
                                      address: UInt32 = DDCDevice.dataAddress) -> (result: DDCReadResult, silent: Bool) {
        transaction.withLock {
            guard !silent else { return (.failed, true) }
            let (result, sawNull) = Self.readVCP(code, subCode: subCode, attempts: attempts, send: { send($0, address: address) },
                                                 receive: { receive($0, address: address) }, pause: { usleep($0) })
            if case .value = result { return (result, false) }
            Self.log.notice("VCP 0x\(String(code, radix: 16), privacy: .public) read on \(self.port, privacy: .public): \(sawNull ? "refused (null message)" : "no valid reply", privacy: .public)")
            return (result, silent)
        }
    }

    static func readVCP(_ code: UInt8, subCode: UInt8?, attempts: Int, send: ([UInt8]) -> SendResult,
                        receive: (Int) -> ReceiveResult, pause: (UInt32) -> Void) -> (DDCReadResult, sawNull: Bool) {
        var sawNull = false; let req = [0x01, code] + (subCode.map { [$0] } ?? [])
        for _ in 0..<max(0, attempts) {
            switch send(req) { case .sent: break; case .failed: pause(30_000); continue; case .timedOut: return (sawNull ? .refused : .failed, sawNull) }
            pause(45_000)
            let r: [UInt8]
            switch receive(12) { case .reply(let reply): r = reply; case .failed: pause(30_000); continue; case .timedOut: return (sawNull ? .refused : .failed, sawNull) }
            if r.count >= 3, r[0] == 0x6E, r[1] == 0x80, r[2] == checksum(0x50, r[0..<2]) { sawNull = true }
            else if r.count >= 11, r[0] == 0x6E, r[1] == 0x88, r[2] == 0x02, r[3] == 0x00,
                    r[4] == code, subCode == nil || r[5] == subCode, checksum(0x50, r[0..<10]) == r[10] {
                return (.value(current: UInt16(r[8]) << 8 | UInt16(r[9]), max: UInt16(r[6]) << 8 | UInt16(r[7])), sawNull)
            }
            pause(40_000)
        }
        return (sawNull ? .refused : .failed, sawNull)
    }

    func readInput() -> DDCReadResult {
        let res: DDCReadResult
        switch inputProtocol {
        case .gigabyte: return read(VCP.gigabyteVendor, subCode: VCP.gigabyteSource)
        case .mccs: res = read(VCP.inputSource)
        case .lg:
            // The LG HDR 4K this was written for doesn't answer; a model that does gets its switches confirmed.
            guard !Self.unansweredLGReads.contains(baseKey) else { return .failed }
            let r = readReportingSilence(VCP.lgInput, attempts: 2, address: Self.lgDataAddress); res = r.result
            // A timeout (the monitor left this Mac) says nothing about the model: only a reply that wasn't one does.
            if case .value = res {} else if !r.silent { Self.unansweredLGReads.insert(baseKey) }
        }
        if case .value(let cur, let max) = res { return .value(current: cur & 0xFF, max: max) }; return res
    }

    @discardableResult func writeInput(_ code: UInt16) -> WriteResult {
        transaction.withLock {
            silent = false; let high = UInt8(code >> 8), low = UInt8(truncatingIfNeeded: code)
            let (payload, address): ([UInt8], UInt32) = switch inputProtocol {
            case .mccs: ([0x03, VCP.inputSource, high, low], Self.dataAddress)
            case .gigabyte: ([0x03, VCP.gigabyteVendor, VCP.gigabyteSource, 0x00, low], Self.dataAddress)
            case .lg: ([0x03, VCP.lgInput, high, low], Self.lgDataAddress)
            }
            return Self.sendTwice(send: { send(payload, address: address) }, pause: { usleep($0) })
        }
    }

    func capabilities() -> String? { transaction.withLock { silent ? nil : Self.readCapabilities(send: { send($0) }, receive: { receive($0) }, pause: { usleep($0) }) } }

    static func readCapabilities(send: ([UInt8]) -> SendResult, receive: (Int) -> ReceiveResult, pause: (UInt32) -> Void) -> String? {
        var bytes: [UInt8] = [], offset = 0, failures = 0
        reading: while failures < 4, offset < 4096 {
            switch send([0xF3, UInt8(offset >> 8), UInt8(offset & 0xFF)]) { case .sent: break; case .failed: failures += 1; continue; case .timedOut: break reading }
            pause(60_000)
            let r: [UInt8]
            switch receive(38) { case .reply(let reply): r = reply; case .failed: failures += 1; continue; case .timedOut: break reading }
            guard r.count >= 6, r[0] == 0x6E else { failures += 1; continue }
            let length = Int(r[1] & 0x7F)
            guard r[2] == 0xE3, length >= 3, length <= 35, r.count > 2 + length,
                  checksum(0x50, r[0..<(2 + length)]) == r[2 + length], Int(r[3]) << 8 | Int(r[4]) == offset else { failures += 1; pause(50_000); continue }
            if length == 3 { break }
            bytes += r[5..<(2 + length)]; offset += length - 3; failures = 0
        }
        return bytes.isEmpty ? nil : String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self)
    }

    static func inputCodes(fromCapabilities caps: String) -> [UInt16] {
        guard let start = caps.range(of: "60("), let end = caps[start.upperBound...].firstIndex(of: ")") else { return [] }
        return caps[start.upperBound..<end].split(separator: " ").compactMap { UInt16($0, radix: 16) }
    }
}

enum InputNames {
    static let standard: [UInt16: String] = [
        0x01: "VGA 1", 0x02: "VGA 2", 0x03: "DVI 1", 0x04: "DVI 2",
        0x05: String(localized: "Composite \(1)"), 0x06: String(localized: "Composite \(2)"),
        0x07: "S-Video 1", 0x08: "S-Video 2",
        0x0C: String(localized: "Component \(1)"), 0x0D: String(localized: "Component \(2)"), 0x0E: String(localized: "Component \(3)"),
        0x0F: "DisplayPort 1", 0x10: "DisplayPort 2", 0x11: "HDMI 1", 0x12: "HDMI 2", 0x13: "HDMI 3", 0x1B: "USB-C",
    ]
    static let common: [UInt16] = [0x0F, 0x10, 0x11, 0x12, 0x13, 0x1B]
    static let gigabyte: [UInt16: String] = [0: "HDMI 1", 1: "HDMI 2", 2: "DisplayPort", 3: "USB-C"]
    /// LG's VCP 0xF4 values (m1ddc's `input-alt`). A USB-C port takes 0xD1 on some models, 0xD2 on others.
    static let lg: [UInt16: String] = [0x90: "HDMI 1", 0x91: "HDMI 2", 0xD0: "DisplayPort 1", 0xD1: "DisplayPort 2 / USB-C", 0xD2: "USB-C"]
    /// Standard code -> LG value, for the ports that map one to one (USB-C doesn't: 0xD1 or 0xD2 by model).
    static let lgForMCCS: [UInt16: UInt16] = [0x0F: 0xD0, 0x10: 0xD1, 0x11: 0x90, 0x12: 0x91]
    static func table(for proto: InputProtocol) -> [UInt16: String] {
        switch proto { case .mccs: standard; case .gigabyte: gigabyte; case .lg: lg }
    }
    static func defaults(for proto: InputProtocol) -> [InputLabel] {
        (proto == .mccs ? common : table(for: proto).keys.sorted()).map { InputLabel(code: $0, name: name($0, protocol: proto)) }
    }
    static func name(_ code: UInt16, protocol proto: InputProtocol = .mccs) -> String {
        table(for: proto)[code] ?? (proto == .gigabyte ? String(localized: "Input \(code)") : String(localized: "Input \(String(format: "0x%02X", code))"))
    }
    static func gigabyteValue(forMCCS code: UInt16) -> UInt16? { [0x11: 0, 0x12: 1, 0x0F: 2, 0x10: 2, 0x1B: 3][code] }
    /// The same port's code in another protocol, or nil when there is no clear one.
    static func translate(_ code: UInt16, from old: InputProtocol, to new: InputProtocol) -> UInt16? {
        switch (old, new) {
        case _ where old == new: code
        case (.mccs, .gigabyte): gigabyteValue(forMCCS: code)
        case (.mccs, .lg): lgForMCCS[code]
        case (.lg, .mccs): lgForMCCS.first { $0.value == code }?.key
        default: nil
        }
    }
    static func hex(_ code: UInt16, protocol proto: InputProtocol = .mccs) -> String { proto == .gigabyte ? "GB \(code)" : String(format: "0x%02X", code) }
}

struct LiveDisplaySource: DisplaySource {
    func scan(chosen: [String: InputProtocol]) -> DisplayScan { let d = DDCDevice.enumerate(chosen: chosen); return DisplayScan(devices: d, inventory: .current(ddcCount: d.count)) }
}
