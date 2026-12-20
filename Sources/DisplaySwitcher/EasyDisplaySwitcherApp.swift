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

    private static func migrateLegacySettings() {
        let domain = Bundle.main.bundleIdentifier ?? ConfigStore.productionBundleID
        guard domain == ConfigStore.productionBundleID else { return }
        let dest = ConfigStore.defaultDirectoryURL
        let legacy = dest.deletingLastPathComponent().appendingPathComponent("DisplaySwitcher", isDirectory: true)
        do { try LegacyNotice.migrate(newDomain: domain, legacy: legacy, destination: dest) } catch {
            let alert = NSAlert(error: error)
            alert.messageText = String(localized: "EasyDisplaySwitcher couldn’t migrate your settings")
            alert.runModal(); exit(EXIT_FAILURE)
        }
    }

    var body: some Scene {
        statusItem.showSettings = { [openSettings] in NSApp.activate(); openSettings() }
        return Settings {
            SettingsView().onDisappear { AppState.shared.flushConfig() }
                .navigationTitle("EasyDisplaySwitcher Settings")
                .environmentObject(AppState.shared).environment(\.locale, MetricFormat.appLocale)
        }.windowResizability(.contentSize)
    }
}

@MainActor
private final class StatusItemController: NSObject, NSApplicationDelegate {
    var showSettings: (() -> Void)?
    private var item: NSStatusItem?, panel: FloatingPanelController?, terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        terminationSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminationSignal?.setEventHandler { NSApp.terminate(nil) }; terminationSignal?.resume()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength); self.item = item
        let button = item.button
        let image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "EasyDisplaySwitcher")
        image?.isTemplate = true; button?.image = image; button?.toolTip = "EasyDisplaySwitcher"
        button?.target = self; button?.action = #selector(statusItemClicked)
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        DispatchQueue.main.async { _ = AppState.shared; _ = AppServices.updater }
        let settings = { [weak self] in self?.panel?.close(); self?.showSettings?() }
        let panel = FloatingPanelController { [weak button] in
            MenuView(openSettings: settings, maxBodyHeight: (button?.window?.screen?.visibleFrame.height).map { max(0, $0 - 130) })
                .environmentObject(AppState.shared).environment(\.locale, MetricFormat.appLocale)
        }
        panel.onSettings = settings; self.panel = panel
    }

    func applicationWillTerminate(_ notification: Notification) { if AppState.isSharedLoaded { AppState.shared.flushConfig() } }

    @objc private func statusItemClicked() {
        guard let item, let button = item.button else { return }
        let ev = NSApp.currentEvent
        if ev?.type == .rightMouseUp || ev?.modifierFlags.contains(.control) == true {
            panel?.close(); item.menu = makeMenu(); button.performClick(nil); item.menu = nil
        } else { panel?.toggle(relativeTo: button) }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(AboutWindow.menuItem { AppServices.about }); menu.addItem(AppServices.updater.makeMenuItem())
        menu.addItem(.separator())
        let settings = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        settings.target = self; menu.addItem(settings)
        menu.addItem(Diagnostics.menuItem(fields: { AppServices.diagnosticsFields() }))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit EasyDisplaySwitcher"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    @objc private func openSettingsWindow() { showSettings?() }
}
