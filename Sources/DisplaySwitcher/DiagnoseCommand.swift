import Carbon.HIToolbox
import EasyKit
import Foundation

/// `EasyDisplaySwitcher --diagnose [--write-current]` prints what the app sees over DDC/CI and exits.
/// Used to check a signed build (hardened runtime) against an unsigned one, and for bug reports.
/// `--write-current` writes each display's current input back to it, which switches nothing.
enum DiagnoseCommand {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        if arguments.contains("--localization") { print(localizationReport()); return true }
        guard arguments.contains("--diagnose") else { return false }
        print(report(writeCurrent: arguments.contains("--write-current")))
        return true
    }

    /// `--localization` (with `-AppleLanguages "(de)"`): a few UI strings as the packaged app resolves them, one
    /// `key<TAB>value` per line, for `scripts/check-localization.sh`.
    static func localizationReport() -> String {
        let copyright = Bundle.main.localizedInfoDictionary?["NSHumanReadableCopyright"] as? String
        let lines = [("language", Bundle.main.preferredLocalizations.first ?? "?"),
                     ("easykit", EasyLanguage.current),
                     ("copyright", copyright ?? "?"),
                     ("Back to Mac", String(localized: "Back to Mac")),
                     ("Add preset", String(localized: "Add preset")),
                     ("Dismiss", String(localized: "Dismiss")),
                     ("Check for Updates…", String(localized: "Check for Updates…")),
                     ("⌃Space", HotKey(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey),
                                       label: "⌃\(HotKeyCenter.spaceName)").shownLabel)]
        return lines.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n")
    }

    static func report(writeCurrent: Bool) -> String {
        var lines: [String] = []
        let info = Bundle.main.infoDictionary ?? [:]
        lines.append("EasyDisplaySwitcher \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))")
        lines.append("Bundle ID: \(Bundle.main.bundleIdentifier ?? "none")")
        lines.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Model: \(hardwareModel())")
        lines.append("Language: \(Bundle.main.preferredLocalizations.first ?? "?")")
        let scan = LiveDisplaySource().scan()
        let entries = DisplayKeys.assign(scan.devices.map { ($0.baseKey, $0.port) })
        lines.append("Inventory: ddc=\(scan.inventory.ddcCount) external=\(scan.inventory.externalCount) builtIn=\(scan.inventory.hasBuiltIn)")
        if let message = scan.inventory.message { lines.append("Message: \(message)") }
        for (entry, device) in zip(entries, scan.devices) {
            // The key holds the EDID serial; bug reports show only vendor-product and whether it's a twin.
            let twin = DisplayKeys.split(entry.key) != nil ? " (identical monitors, told apart by port)" : ""
            lines.append("Display \(DiagnoseCommand.model(of: entry.baseKey))\(twin)")
            lines.append("  name=\(device.productName) port=\(device.port) protocol=\(device.inputProtocol)")
            let read = device.readInput()
            lines.append("  read=\(describe(read))")
            if device.inputProtocol == .mccs {
                let caps = device.capabilities()
                lines.append("  capabilities=\(caps.map { "\($0.count) chars" } ?? "none")")
                if let caps {
                    let codes = DDCDevice.inputCodes(fromCapabilities: caps).map { String(format: "0x%02X", $0) }
                    lines.append("  inputCodes=\(codes.joined(separator: ","))")
                }
            }
            if writeCurrent, case .value(let current, _) = read {
                lines.append("  writeCurrent(\(current))=\(device.writeInput(current))")
            }
        }
        lines.append(hotKeyCheck())
        lines.append(hotKeyCallbackCheck())
        return lines.joined(separator: "\n")
    }

    /// `vendor-product` from a `vendor-product-serial` key, without the serial.
    static func model(of baseKey: String) -> String {
        let parts = baseKey.split(separator: "-")
        return parts.count >= 3 ? parts.prefix(2).joined(separator: "-") : baseKey
    }

    private static func describe(_ result: DDCReadResult) -> String {
        switch result {
        case .value(let current, let max): return "input \(current) (max \(max))"
        case .refused: return "refused"
        case .failed: return "no reply"
        }
    }

    private static let shortcut = HotKey(keyCode: UInt32(kVK_F13), carbonModifiers: UInt32(controlKey | optionKey | cmdKey),
                                         label: "⌃⌥⌘F13")

    static func hotKeyCheck() -> String {
        let prefix = "HotKey register \(shortcut.label): "
        guard let target = GetApplicationEventTarget() else { return prefix + "no target" }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: HotKeyCenter.signature, id: 0)
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, id, target, 0, &ref)
        guard status == noErr, let ref else { return prefix + "status \(status)" }
        let removed = UnregisterEventHotKey(ref)
        return prefix + (removed == noErr ? "ok" : "unregister status \(removed)")
    }

    /// Exercise the Carbon handler using an isolated registration and a synthetic event.
    static func hotKeyCallbackCheck() -> String {
        let center = HotKeyCenter()
        var fired = false
        center.register([(shortcut, { fired = true })])
        guard let registered = center.registeredID, let target = GetApplicationEventTarget() else {
            return "HotKey callback ⌃⌥⌘F13: not registered"
        }
        defer { center.register([]) }
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0,
                          EventAttributes(kEventAttributeNone), &event) == noErr, let event else {
            return "HotKey callback ⌃⌥⌘F13: no event"
        }
        defer { ReleaseEvent(event) }
        var id = EventHotKeyID(signature: HotKeyCenter.signature, id: registered)
        guard SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          MemoryLayout<EventHotKeyID>.size, &id) == noErr else { return "HotKey callback ⌃⌥⌘F13: invalid event" }
        let status = SendEventToEventTarget(event, target)
        let deadline = Date().addingTimeInterval(1)
        while !fired, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return "HotKey callback ⌃⌥⌘F13: \(fired ? "fired" : "not fired (status \(status))")"
    }

    private static func hardwareModel() -> String {
        var size = 256
        var model = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0, model.contains(0) else { return "?" }
        return String(cString: model)
    }
}
