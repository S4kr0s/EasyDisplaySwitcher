import EasyKit
import EasyUpdater
import SwiftUI

@main
struct EasyDisplaySwitcherApp: App {
    @NSApplicationDelegateAdaptor(StatusItemController.self) private var statusItem
    @Environment(\.openSettings) private var openSettings

    init() {
        if DiagnoseCommand.runIfRequested() { exit(EXIT_SUCCESS) }
        Self.migrateLegacySettings()
    }

    /// Moves Display Switcher's preferences and configuration to this bundle ID on the first launch. Test copies
    /// with another bundle ID skip it, so they never take the folder from an installed old app.
    private static func migrateLegacySettings() {
        let newDomain = Bundle.main.bundleIdentifier ?? ConfigStore.productionBundleID
        guard newDomain == ConfigStore.productionBundleID else { return }
        let destination = ConfigStore.defaultDirectoryURL
        let legacy = destination.deletingLastPathComponent().appendingPathComponent("DisplaySwitcher", isDirectory: true)
        do {
            try LegacyNotice.migrate(newDomain: newDomain, legacy: legacy, destination: destination)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = String(localized: "EasyDisplaySwitcher couldn’t migrate your settings")
            alert.runModal()
            exit(EXIT_FAILURE)
        }
    }

    var body: some Scene {
        // The panel has its own hosting view. Give it the Settings action from the app's scene.
        statusItem.showSettings = { [openSettings] in
            NSApp.activate()
            openSettings()
        }
        return Settings {
            SettingsView()
                .onDisappear { AppState.shared.flushConfig() }
                .navigationTitle("EasyDisplaySwitcher Settings")
                .environmentObject(AppState.shared)
                .environment(\.locale, MetricFormat.appLocale)
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
private final class StatusItemController: NSObject, NSApplicationDelegate {
    var showSettings: (() -> Void)?
    private var item: NSStatusItem?
    private var panel: FloatingPanelController?
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Quit normally on SIGTERM (`kill`), so Sparkle installs a downloaded update as it does after Quit.
        signal(SIGTERM, SIG_IGN)
        terminationSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminationSignal?.setEventHandler { NSApp.terminate(nil) }
        terminationSignal?.resume()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        let button = item.button
        let image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "EasyDisplaySwitcher")
        image?.isTemplate = true
        button?.image = image
        button?.toolTip = "EasyDisplaySwitcher"
        button?.target = self
        button?.action = #selector(statusItemClicked)
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        DispatchQueue.main.async {
            _ = AppState.shared
            _ = AppServices.updater
        }
        let settings = { [weak self] in
            self?.panel?.close()
            self?.showSettings?()
        }
        let panel = FloatingPanelController { [weak button] in
            let height = button?.window?.screen?.visibleFrame.height
            MenuView(openSettings: settings, maxBodyHeight: height.map { max(0, $0 - 130) })
                .environmentObject(AppState.shared)
                .environment(\.locale, MetricFormat.appLocale)
        }
        panel.onSettings = settings
        self.panel = panel
    }

    func applicationWillTerminate(_ notification: Notification) { AppState.shared.flushConfig() }

    /// Click opens the panel; right-click (or Control-click) shows the app menu.
    @objc private func statusItemClicked() {
        guard let item, let button = item.button else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            panel?.close()
            item.menu = makeMenu()
            button.performClick(nil)   // shows the menu attached to the item
            item.menu = nil
        } else {
            panel?.toggle(relativeTo: button)
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(AboutWindow.menuItem { AppServices.about })
        menu.addItem(AppServices.updater.makeMenuItem())
        menu.addItem(.separator())
        let settings = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(Diagnostics.menuItem(fields: { AppServices.diagnosticsFields() }))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit EasyDisplaySwitcher"),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    @objc private func openSettingsWindow() { showSettings?() }
}
