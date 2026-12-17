import AppKit
import EasyKit
import EasyUpdater

/// The app-wide updater, About and diagnostics. Created on first use from the UI or at launch, never by
/// `--diagnose` or the tests, so they don't start Sparkle.
@MainActor
enum AppServices {
    static let repository = URL(string: "https://github.com/S4kr0s/EasyDisplaySwitcher") ?? Bundle.main.bundleURL

    /// Sparkle runs only in builds whose Info.plist has `SUFeedURL` and `SUPublicEDKey` (release builds).
    static let updater = AppUpdater()

    static var about: AboutInfo {
        AboutInfo(license: "GPL-3.0", repository: repository, diagnosticsFields: { diagnosticsFields() })
    }

    static func showAbout() {
        NSApp.activate()
        AboutWindow.show(about)
    }

    /// What the app sees, for Copy Diagnostics. Product names, ports and states only: no EDID serials.
    static func diagnosticsFields(state: AppState? = nil) -> [DiagnosticsField] {
        let state = state ?? .shared
        let inventory = state.inventory
        var fields = [
            DiagnosticsField("Updates", updater.isAvailable ? (updater.automaticallyChecksForUpdates ? "automatic" : "manual") : "not set up"),
            DiagnosticsField("Displays", "DDC/CI \(inventory.ddcCount), external \(inventory.externalCount), built-in \(inventory.hasBuiltIn ? "yes" : "no")"),
        ]
        for display in state.displays {
            let device = display.device
            fields.append(DiagnosticsField("Display \(device.port)",
                                           "\(device.productName), \(device.inputProtocol), \(describe(display.status))"))
        }
        // What `--diagnose` adds, from state already held: it scans DDC/CI, which can't block the main thread here.
        for display in state.displays {
            let inputs = state.config.displays[display.key]?.inputs ?? []
            let codes = { (list: [InputLabel]) in list.map { String($0.code) }.joined(separator: " ") }
            let hidden = inputs.filter(\.hidden)
            fields.append(DiagnosticsField("Display \(display.device.port) inputs",
                                           "model \(DiagnoseCommand.model(of: display.device.baseKey)), codes \(codes(inputs))"
                                           + (hidden.isEmpty ? "" : ", hidden \(codes(hidden))")))
            fields.append(DiagnosticsField("Display \(display.device.port) capabilities", capabilities(of: display, in: state)))
        }
        let problems = state.hotKeyProblems.values
        let withShortcut = state.config.presets.filter { $0.hotKey != nil }.count
        fields.append(DiagnosticsField("Presets", "\(state.config.presets.count), shortcut problems \(problems.count)"))
        fields.append(DiagnosticsField("Shortcuts",
                                       "\(withShortcut) set, \(state.hotKeysPaused ? 0 : withShortcut - problems.count) registered, "
                                       + "paused \(state.hotKeysPaused ? "yes" : "no")"))
        fields.append(DiagnosticsField("HotKey check", DiagnoseCommand.hotKeyCheck()))
        return fields
    }

    /// The capabilities result `--diagnose` reports, from the probe made when the display first appeared.
    private static func capabilities(of display: LiveDisplay, in state: AppState) -> String {
        guard state.inputProtocol(of: display.key) == .mccs else { return "not used (\(display.device.inputProtocol))" }
        guard let result = state.capabilityCodes[display.key] else { return "not read yet" }
        guard let codes = result else { return "no reply" }
        return codes.isEmpty ? "no input codes" : "input codes " + codes.map(String.init).joined(separator: " ")
    }

    private static func describe(_ status: DisplayStatus) -> String {
        switch status {
        case .reading: return "reading"
        case .input(let code): return "input \(code)"
        case .refused: return "DDC/CI refused"
        case .failed: return "no reply"
        }
    }
}
