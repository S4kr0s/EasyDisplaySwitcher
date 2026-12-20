import CoreGraphics
import Foundation

protocol DisplayDevice: AnyObject, Sendable {
    var baseKey: String { get }; var productName: String { get }; var port: String { get }; var inputProtocol: InputProtocol { get }
    func readInput() -> DDCReadResult; func writeInput(_ code: UInt16) -> WriteResult; func capabilities() -> String?
}
/// `chosen`: switching methods the user picked, by display key (see `Config.chosenProtocols`).
protocol DisplaySource: Sendable { func scan(chosen: [String: InputProtocol]) -> DisplayScan }
extension DisplayDevice { var flightKey: String { DisplayKeys.qualified(baseKey, port: port) } }
struct DisplayScan { var devices: [any DisplayDevice]; var inventory: DisplayInventory }

struct DisplayInventory: Equatable {
    var ddcCount = 0, externalCount = 0, hasBuiltIn = false
    var unreachableCount: Int { max(0, externalCount - ddcCount) }

    var message: String? {
        if ddcCount == 0 && externalCount == 0 {
            return hasBuiltIn ? String(localized: "No external display connected. Built-in displays can’t switch inputs. Connect a monitor that supports DDC/CI.")
                              : String(localized: "No external display found. Connect a monitor that supports DDC/CI.")
        }
        if ddcCount == 0 { return String(localized: "None of the external displays macOS sees answers over DDC/CI. DisplayLink adapters, many docks and some HDMI adapters don’t pass DDC/CI through. Connect the monitor directly over USB-C, DisplayPort or the Mac’s HDMI port.") }
        if unreachableCount > 0 { return String(localized: "\(unreachableCount) of \(externalCount) external displays can’t be controlled over DDC/CI (DisplayLink, a dock or an adapter in between, or AirPlay or Sidecar).") }
        return nil
    }

    static func current(ddcCount: Int) -> DisplayInventory {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return DisplayInventory(ddcCount: ddcCount) }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return DisplayInventory(ddcCount: ddcCount) }
        var inv = DisplayInventory(ddcCount: ddcCount)
        for id in ids.prefix(Int(count)) {
            if CGDisplayIsBuiltin(id) != 0 { inv.hasBuiltIn = true }
            else if CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay { inv.externalCount += 1 }
        }
        return inv
    }
}

enum DisplayKeys {
    static let separator: Character = "@"; private static let suffix = #/@(dispext[0-9]+)\z/#
    struct Entry: Equatable { let key, baseKey, port: String }
    enum Resolution: Equatable { case found(String), ambiguous, missing }

    static func qualified(_ base: String, port: String) -> String { "\(base)\(separator)\(port)" }
    static func split(_ key: String) -> (base: String, port: String)? { key.firstMatch(of: suffix).map { (String(key[..<$0.range.lowerBound]), String($0.1)) } }

    static func assign(_ devices: [(baseKey: String, port: String)], known: Set<String> = []) -> [Entry] {
        var counts: [String: Int] = [:], uses: [String: Int] = [:]
        for d in devices { counts[d.baseKey, default: 0] += 1 }
        let entries = devices.map { d -> Entry in
            let pk = qualified(d.baseKey, port: d.port)
            return Entry(key: counts[d.baseKey, default: 0] > 1 || known.contains(pk) ? pk : d.baseKey, baseKey: d.baseKey, port: d.port)
        }
        for e in entries { uses[e.key, default: 0] += 1 }
        return entries.map { uses[$0.key, default: 0] > 1 && $0.key == $0.baseKey ? Entry(key: qualified($0.baseKey, port: $0.port), baseKey: $0.baseKey, port: $0.port) : $0 }
    }

    static func resolve(_ target: String, in live: [Entry]) -> Resolution {
        if live.contains(where: { $0.key == target }) { return .found(target) }
        if let (base, port) = split(target) { return live.first { $0.baseKey == base && $0.port == port }.map { .found($0.key) } ?? .missing }
        let matches = live.filter { $0.baseKey == target }
        return matches.isEmpty ? .missing : (matches.count == 1 ? .found(matches[0].key) : .ambiguous)
    }

    static func resolveAll(_ targets: [String: UInt16], in live: [Entry]) -> (found: [String: UInt16], ambiguous: [String], missing: [String: UInt16]) {
        var found: [String: (code: UInt16, qualified: Bool)] = [:], ambiguous: [String] = [], missing: [String: UInt16] = [:]
        for (target, code) in targets.sorted(by: { $0.key < $1.key }) {
            switch resolve(target, in: live) {
            case .found(let key):
                let q = split(target) != nil; if let ex = found[key], ex.qualified || !q { continue }; found[key] = (code, q)
            case .ambiguous: ambiguous.append(target)
            case .missing: missing[target] = code
            }
        }
        return (found.mapValues(\.code), ambiguous, missing)
    }
}

enum WriteResult: Equatable { case sent, sentThenSilent, failed }

enum SwitchOutcome: Equatable {
    case sendFailed, switched, unconfirmed, stayed(actual: UInt16)
    var severity: Int { switch self { case .switched: 0; case .unconfirmed: 1; case .stayed: 2; case .sendFailed: 3 } }

    static func evaluate(requested: UInt16, sent: Bool, readBack: DDCReadResult?) -> SwitchOutcome {
        guard sent else { return .sendFailed }
        guard case .value(let actual, _)? = readBack else { return .unconfirmed }
        return actual == requested ? .switched : .stayed(actual: actual)
    }

    func message(display: String, requested: String, actual: (UInt16) -> String) -> String? {
        switch self {
        case .switched: nil
        case .sendFailed: String(localized: "Couldn’t send the switch command to \(display). Check that DDC/CI is on in the monitor’s menu, or try another port or cable (HDMI adapters often block DDC/CI).")
        case .unconfirmed: String(localized: "Sent \(requested) to \(display). The monitor doesn’t report its input, so the switch can’t be confirmed.")
        case .stayed(let code): String(localized: "\(display) didn’t switch to \(requested) (still on \(actual(code))).")
        }
    }
}
