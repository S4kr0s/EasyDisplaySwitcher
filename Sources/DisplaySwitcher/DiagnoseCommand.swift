import Carbon.HIToolbox
import EasyKit
import Foundation

enum DiagnoseCommand {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        if arguments.contains("--localization") { print(localizationReport()); return true }
        guard arguments.contains("--diagnose") else { return false }
        print(report(writeCurrent: arguments.contains("--write-current"))); return true
    }

    static func localizationReport() -> String {
        let copyright = Bundle.main.localizedInfoDictionary?["NSHumanReadableCopyright"] as? String
        return [("language", Bundle.main.preferredLocalizations.first ?? "?"), ("easykit", EasyLanguage.current),
                ("copyright", copyright ?? "?"), ("Back to Mac", String(localized: "Back to Mac")),
                ("Add preset", String(localized: "Add preset")), ("Dismiss", String(localized: "Dismiss")),
                ("Check for Updates…", String(localized: "Check for Updates…")),
                ("⌃Space", HotKey(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey), label: "⌃\(HotKeyCenter.spaceName)").shownLabel)]
            .map { "\($0.0)\t\($0.1)" }.joined(separator: "\n")
    }

    static func report(writeCurrent: Bool) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        var lines = ["EasyDisplaySwitcher \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))",
                     "Bundle ID: \(Bundle.main.bundleIdentifier ?? "none")",
                     "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
                     "Model: \(hardwareModel())", "Language: \(Bundle.main.preferredLocalizations.first ?? "?")"]
        // Read-only (load() would move an invalid file aside): a display set to LG's method is probed with it.
        let saved = (try? Data(contentsOf: ConfigStore().fileURL)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
        let scan = LiveDisplaySource().scan(chosen: saved?.chosenProtocols ?? [:])
        let entries = DisplayKeys.assign(scan.devices.map { ($0.baseKey, $0.port) })
        lines.append("Inventory: ddc=\(scan.inventory.ddcCount) external=\(scan.inventory.externalCount) builtIn=\(scan.inventory.hasBuiltIn)")
        if let msg = scan.inventory.message { lines.append("Message: \(msg)") }
        for (entry, dev) in zip(entries, scan.devices) {
            let twin = DisplayKeys.split(entry.key) != nil ? " (identical monitors, told apart by port)" : ""
            lines.append("Display \(model(of: entry.baseKey))\(twin)")
            lines.append("  name=\(dev.productName) port=\(dev.port) protocol=\(dev.inputProtocol)")
            let read = dev.readInput()
            lines.append("  read=\(describe(read))")
            if dev.inputProtocol == .mccs {
                let caps = dev.capabilities()
                lines.append("  capabilities=\(caps.map { "\($0.count) chars" } ?? "none")")
                if let caps { lines.append("  inputCodes=\(DDCDevice.inputCodes(fromCapabilities: caps).map { String(format: "0x%02X", $0) }.joined(separator: ","))") }
            }
            if writeCurrent, case .value(let c, _) = read { lines.append("  writeCurrent(\(c))=\(dev.writeInput(c))") }
        }
        return (lines + [hotKeyCheck(), hotKeyCallbackCheck()]).joined(separator: "\n")
    }

    static func model(of baseKey: String) -> String {
        let parts = baseKey.split(separator: "-")
        return parts.count >= 3 ? parts.prefix(2).joined(separator: "-") : baseKey
    }

    private static func describe(_ r: DDCReadResult) -> String {
        switch r { case .value(let c, let m): "input \(c) (max \(m))"; case .refused: "refused"; case .failed: "no reply" }
    }

    private static let shortcut = HotKey(keyCode: UInt32(kVK_F13), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘F13")

    static func hotKeyCheck() -> String {
        let p = "HotKey register \(shortcut.label): "
        guard let target = GetApplicationEventTarget() else { return p + "no target" }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, EventHotKeyID(signature: HotKeyCenter.signature, id: 0), target, 0, &ref)
        guard status == noErr, let ref else { return p + "status \(status)" }
        let rem = UnregisterEventHotKey(ref)
        return p + (rem == noErr ? "ok" : "unregister status \(rem)")
    }

    static func hotKeyCallbackCheck() -> String {
        let center = HotKeyCenter(); var fired = false
        center.register([(shortcut, { fired = true })])
        guard let reg = center.registeredID, let target = GetApplicationEventTarget() else { return "HotKey callback ⌃⌥⌘F13: not registered" }
        defer { center.register([]) }
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &event) == noErr, let event else {
            return "HotKey callback ⌃⌥⌘F13: no event"
        }
        defer { ReleaseEvent(event) }
        var id = EventHotKeyID(signature: HotKeyCenter.signature, id: reg)
        guard SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id) == noErr else {
            return "HotKey callback ⌃⌥⌘F13: invalid event"
        }
        let status = SendEventToEventTarget(event, target), deadline = Date().addingTimeInterval(1)
        while !fired, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return "HotKey callback ⌃⌥⌘F13: \(fired ? "fired" : "not fired (status \(status))")"
    }

    private static func hardwareModel() -> String {
        var size = 256, model = [CChar](repeating: 0, count: 256)
        return sysctlbyname("hw.model", &model, &size, nil, 0) == 0 && model.contains(0) ? String(cString: model) : "?"
    }
}
