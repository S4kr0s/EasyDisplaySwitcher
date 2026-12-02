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
        // The switching methods picked in Settings, so a display set to LG's command is probed with it.
        let scan = LiveDisplaySource().scan(chosen: ConfigStore().load().chosenProtocols)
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

    /// Registers and unregisters ⌃⌥⌘F13, a shortcut nothing else should use, to show global hotkeys work.
    static func hotKeyCheck() -> String {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x4453_5754), id: 999)
        let status = RegisterEventHotKey(UInt32(kVK_F13), UInt32(controlKey | optionKey | cmdKey), id,
                                         GetApplicationEventTarget(), 0, &ref)
        if let ref { UnregisterEventHotKey(ref) }
        return "HotKey register ⌃⌥⌘F13: \(status == noErr ? "ok" : "status \(status)")"
    }

    /// Registers ⌃⌥⌘F13 through `HotKeyCenter` and sends it a synthetic hot-key-pressed event, so the production
    /// Carbon handler runs and must call the binding. Only for `--diagnose`: in the app it would replace the
    /// presets' shortcuts. No key is pressed, so no Accessibility permission is involved.
    static func hotKeyCallbackCheck() -> String {
        let center = HotKeyCenter.shared // the Carbon handler dispatches to the shared center
        var fired = false
        let combo = HotKey(keyCode: UInt32(kVK_F13), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘F13")
        let refused = center.register([(combo, { fired = true })])
        defer { center.register([]) }
        guard refused.isEmpty else { return "HotKey callback ⌃⌥⌘F13: not registered" }
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0,
                          EventAttributes(kEventAttributeNone), &event) == noErr, let event else {
            return "HotKey callback ⌃⌥⌘F13: no event"
        }
        defer { ReleaseEvent(event) }
        var id = EventHotKeyID(signature: HotKeyCenter.signature, id: 1) // the first binding's id
        SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          MemoryLayout<EventHotKeyID>.size, &id)
        let status = SendEventToEventTarget(event, GetApplicationEventTarget())
        let deadline = Date().addingTimeInterval(1)
        while !fired, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return "HotKey callback ⌃⌥⌘F13: \(fired ? "fired" : "not fired (status \(status))")"
    }

    private static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(cString: model)
    }
}
