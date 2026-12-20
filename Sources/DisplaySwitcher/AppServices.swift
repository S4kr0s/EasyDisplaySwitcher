import AppKit
import EasyKit
import EasyUpdater

@MainActor enum AppServices {
    static let repository = URL(string: "https://github.com/S4kr0s/EasyDisplaySwitcher") ?? Bundle.main.bundleURL
    static let updater = AppUpdater()
    static var about: AboutInfo { AboutInfo(license: "GPL-3.0", repository: repository, diagnosticsFields: { diagnosticsFields() }) }

    static func showAbout() { NSApp.activate(); AboutWindow.show(about) }

    static func diagnosticsFields(state: AppState? = nil) -> [DiagnosticsField] {
        let s = state ?? .shared, inv = s.inventory
        var fields = [
            DiagnosticsField("Updates", updater.isAvailable ? (updater.automaticallyChecksForUpdates ? "automatic" : "manual") : "not set up"),
            DiagnosticsField("Displays", "DDC/CI \(inv.ddcCount), external \(inv.externalCount), built-in \(inv.hasBuiltIn ? "yes" : "no")"),
        ]
        for d in s.displays {
            let dev = d.device
            let st = switch d.status { case .reading: "reading"; case .input(let c): "input \(c)"; case .refused: "DDC/CI refused"; case .failed: "no reply" }
            fields.append(DiagnosticsField("Display \(dev.port)", "\(dev.productName), \(dev.inputProtocol), \(st)"))
        }
        let join = { (list: [InputLabel]) in list.map { String($0.code) }.joined(separator: " ") }
        for d in s.displays {
            let inputs = s.config.displays[d.key]?.inputs ?? [], hidden = inputs.filter(\.hidden)
            fields.append(DiagnosticsField("Display \(d.device.port) inputs",
                "model \(DiagnoseCommand.model(of: d.device.baseKey)), codes \(join(inputs))" + (hidden.isEmpty ? "" : ", hidden \(join(hidden))")))
            let caps: String = s.inputProtocol(of: d.key) != .mccs ? "not used (\(d.device.inputProtocol))"
                : s.capabilityCodes[d.key].map { $0.map { $0.isEmpty ? "no input codes" : "input codes " + $0.map(String.init).joined(separator: " ") } ?? "no reply" }
                ?? "not read yet"
            fields.append(DiagnosticsField("Display \(d.device.port) capabilities", caps))
        }
        let probs = s.hotKeyProblems.count, withKey = s.config.presets.filter { $0.hotKey != nil }.count
        fields += [
            DiagnosticsField("Presets", "\(s.config.presets.count), shortcut problems \(probs)"),
            DiagnosticsField("Shortcuts", "\(withKey) set, \(s.hotKeysPaused ? 0 : withKey - probs) registered, paused \(s.hotKeysPaused ? "yes" : "no")"),
            DiagnosticsField("HotKey check", DiagnoseCommand.hotKeyCheck()),
        ]
        return fields
    }
}
