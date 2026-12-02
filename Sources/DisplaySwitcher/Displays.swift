import CoreGraphics
import Foundation

/// A display the app can talk to over DDC/CI. `DDCDevice` is the real one; tests use fakes.
/// Every method that talks to the monitor blocks: call it on `DDCDevice.queue`.
protocol DisplayDevice: AnyObject, Sendable {
    /// Identity from the EDID (vendor-product-serial), or `port-<port>` when the EDID is unknown.
    /// Identical monitors without a serial share it; `DisplayKeys` tells them apart.
    var baseKey: String { get }
    var productName: String { get }
    /// e.g. "dispext0".
    var port: String { get }
    var inputProtocol: InputProtocol { get }
    func readInput() -> DDCReadResult
    func writeInput(_ code: UInt16) -> WriteResult
    func capabilities() -> String?
}

/// Where displays come from. Blocking; called on `DDCDevice.queue`.
protocol DisplaySource: Sendable {
    /// `chosen`: switching methods the user picked, by display key (see `Config.chosenProtocols`).
    func scan(chosen: [String: InputProtocol]) -> DisplayScan
}

struct DisplayScan {
    var devices: [any DisplayDevice]
    var inventory: DisplayInventory
}

/// What macOS sees compared with what answers over DDC/CI, so the panel can say why a display is missing.
struct DisplayInventory: Equatable {
    /// Displays found on the DDC/CI path.
    var ddcCount = 0
    /// External, online displays macOS knows about (including DisplayLink, Sidecar and AirPlay).
    var externalCount = 0
    var hasBuiltIn = false

    /// External displays macOS shows that can't be reached over DDC/CI.
    var unreachableCount: Int { max(0, externalCount - ddcCount) }

    /// A sentence for the panel, or nil when every external display is reachable.
    var message: String? {
        if ddcCount == 0 && externalCount == 0 {
            return hasBuiltIn
                ? String(localized: "No external display connected. Built-in displays can’t switch inputs. Connect a monitor that supports DDC/CI.")
                : String(localized: "No external display found. Connect a monitor that supports DDC/CI.")
        }
        if ddcCount == 0 {
            return String(localized: "None of the external displays macOS sees answers over DDC/CI. DisplayLink adapters, many docks and some HDMI adapters don’t pass DDC/CI through. Connect the monitor directly over USB-C, DisplayPort or the Mac’s HDMI port.")
        }
        if unreachableCount > 0 {
            return String(localized: "\(unreachableCount) of \(externalCount) external displays can’t be controlled over DDC/CI (DisplayLink, a dock or an adapter in between, or AirPlay or Sidecar).")
        }
        return nil
    }

    /// Reads the online displays from Core Graphics.
    static func current(ddcCount: Int) -> DisplayInventory {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return DisplayInventory(ddcCount: ddcCount) }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return DisplayInventory(ddcCount: ddcCount) }
        var inventory = DisplayInventory(ddcCount: ddcCount)
        for id in ids.prefix(Int(count)) {
            if CGDisplayIsBuiltin(id) != 0 { inventory.hasBuiltIn = true; continue }
            // A hardware mirror shows up twice; count the display, not the mirror. AirPlay and Sidecar displays
            // count too (no public API tells them apart reliably), so the message names them as a cause.
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { continue }
            inventory.externalCount += 1
        }
        return inventory
    }
}

/// Keys for live devices and how saved keys (in `Config` and presets) find them again.
///
/// A device whose base key is unique among the live devices uses the base key, so existing configurations keep
/// working. Identical monitors (same base key) each get `<base>@<port>`. A saved `<base>@<port>` finds the device
/// with that base key on that port, also when it is the only one left. A saved plain `<base>` finds a device only
/// while exactly one live device has that base key; with two it is ambiguous and nothing is switched.
enum DisplayKeys {
    static let separator: Character = "@"

    struct Entry: Equatable {
        let key: String
        let baseKey: String
        let port: String
    }

    enum Resolution: Equatable {
        case found(String)
        /// Several identical displays match a plain base key.
        case ambiguous
        case missing
    }

    static func qualified(_ base: String, port: String) -> String { "\(base)\(separator)\(port)" }

    /// Splits `<base>@dispextN` into its parts; nil for a plain key.
    static func split(_ key: String) -> (base: String, port: String)? {
        guard let at = key.lastIndex(of: separator) else { return nil }
        let port = String(key[key.index(after: at)...])
        guard port.range(of: #"^dispext\d+$"#, options: .regularExpression) != nil else { return nil }
        return (String(key[..<at]), port)
    }

    /// Identical monitors get port-qualified keys. A monitor left alone keeps its port key when `known` (saved
    /// settings) has it, so what was set up for it while its twin was connected stays; otherwise the plain key.
    static func assign(_ devices: [(baseKey: String, port: String)], known: Set<String> = []) -> [Entry] {
        var counts: [String: Int] = [:]
        for device in devices { counts[device.baseKey, default: 0] += 1 }
        let entries = devices.map { device in
            let portKey = qualified(device.baseKey, port: device.port)
            let key = counts[device.baseKey, default: 0] > 1 || known.contains(portKey) ? portKey : device.baseKey
            return Entry(key: key, baseKey: device.baseKey, port: device.port)
        }
        // A serial can itself end in "@dispextN": a plain key that equals a twin's port key gets its port too, so
        // every key names one monitor.
        var uses: [String: Int] = [:]
        for entry in entries { uses[entry.key, default: 0] += 1 }
        return entries.map { entry in
            guard uses[entry.key, default: 0] > 1, entry.key == entry.baseKey else { return entry }
            return Entry(key: qualified(entry.baseKey, port: entry.port), baseKey: entry.baseKey, port: entry.port)
        }
    }

    static func resolve(_ target: String, in live: [Entry]) -> Resolution {
        if live.contains(where: { $0.key == target }) { return .found(target) }
        if let (base, port) = split(target) {
            return live.first { $0.baseKey == base && $0.port == port }.map { .found($0.key) } ?? .missing
        }
        let matches = live.filter { $0.baseKey == target }
        switch matches.count {
        case 0: return .missing
        case 1: return .found(matches[0].key)
        default: return .ambiguous
        }
    }

    /// Resolves all of a preset's targets at once. When two targets land on the same display (a plain legacy
    /// target and a port-qualified one for the twin that's left), the port-qualified one wins, so each display
    /// gets one command.
    static func resolveAll(_ targets: [String: UInt16], in live: [Entry])
        -> (found: [String: UInt16], ambiguous: [String], missing: [String: UInt16]) {
        var found: [String: (code: UInt16, qualified: Bool)] = [:]
        var ambiguous: [String] = []
        var missing: [String: UInt16] = [:]
        for (target, code) in targets.sorted(by: { $0.key < $1.key }) {
            switch resolve(target, in: live) {
            case .found(let key):
                let qualified = split(target) != nil
                if let existing = found[key], existing.qualified || !qualified { continue }
                found[key] = (code, qualified)
            case .ambiguous: ambiguous.append(target)
            case .missing: missing[target] = code
            }
        }
        return (found.mapValues(\.code), ambiguous, missing)
    }
}

/// How a switch command went out.
enum WriteResult: Equatable {
    case sent
    /// The first send went out, then the port stopped answering (the repeat timed out): a read-back would only time
    /// out again.
    case sentThenSilent
    case failed
}

/// What happened after a switch command, from the write result and the read-back.
enum SwitchOutcome: Equatable {
    /// The I2C write itself failed.
    case sendFailed
    case switched
    /// Sent, but the monitor doesn't report its input (many stop answering on another input).
    case unconfirmed
    /// The monitor answered with a different input: it ignored the command.
    case stayed(actual: UInt16)

    /// How much the user needs to know: within one preset a milder result doesn't replace a worse one.
    var severity: Int {
        switch self {
        case .switched: return 0
        case .unconfirmed: return 1
        case .stayed: return 2
        case .sendFailed: return 3
        }
    }

    static func evaluate(requested: UInt16, sent: Bool, readBack: DDCReadResult?) -> SwitchOutcome {
        guard sent else { return .sendFailed }
        guard case .value(let actual, _)? = readBack else { return .unconfirmed }
        return actual == requested ? .switched : .stayed(actual: actual)
    }

    /// The panel message for this outcome, or nil when nothing needs saying.
    func message(display: String, requested: String, actual: (UInt16) -> String) -> String? {
        switch self {
        case .switched: return nil
        case .sendFailed:
            return String(localized: "Couldn’t send the switch command to \(display). Check that DDC/CI is on in the monitor’s menu, or try another port or cable (HDMI adapters often block DDC/CI).")
        case .unconfirmed:
            return String(localized: "Sent \(requested) to \(display). The monitor doesn’t report its input, so the switch can’t be confirmed.")
        case .stayed(let code):
            return String(localized: "\(display) didn’t switch to \(requested) (still on \(actual(code))).")
        }
    }
}
