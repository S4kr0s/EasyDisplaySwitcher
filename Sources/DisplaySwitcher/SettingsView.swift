import EasyKit
import EasyUpdater
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            DisplaysTab().tabItem { Label("Displays", systemImage: "display.2") }
            PresetsTab().tabItem { Label("Presets and shortcuts", systemImage: "keyboard") }
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }
        }
        .font(EasyTokens.body)
        .foregroundStyle(EasyTokens.ink)
        .tint(EasyTokens.inkSecondary)
        .symbolRenderingMode(.monochrome)
        .frame(width: 680, height: 500)
        .background(EasyTokens.surfaceWindow)
    }
}

private struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: EasyTokens.space3) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EasyTokens.space4)
        }
        .background(EasyTokens.surfaceWindow)
    }
}

// MARK: Displays

private struct DisplaysTab: View {
    @EnvironmentObject var state: AppState
    @State private var selection: String?

    private var keys: [String] {
        state.config.displays.values.sorted { $0.displayName < $1.displayName }.map(\.key)
    }

    var body: some View {
        HSplitView {
            List(keys, id: \.self, selection: $selection) { key in
                let online = state.displays.contains { $0.id == key }
                HStack {
                    Image(systemName: "display")
                    Text(state.config.displays[key]?.displayName ?? key)
                    Spacer()
                    Circle().fill(online ? EasyTokens.live : EasyTokens.inkSecondary).frame(width: 7, height: 7)
                        .accessibilityLabel(online ? String(localized: "Online") : String(localized: "Offline"))
                }
            }
            .scrollContentBackground(.hidden)
            .frame(minWidth: 170, maxWidth: 200)

            if let key = selection ?? keys.first, state.config.displays[key] != nil {
                DisplayDetail(key: key).id(key)
            } else {
                Text("No displays yet").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// SwiftUI can query a row after removal, reordering or a protocol change. Resolve by identity
// on every access. Late writes must never recreate a display or edit the row that replaced it.
extension AppState {
    func displayBinding(_ key: String) -> Binding<DisplayConfig> {
        Binding(get: { self.config.displays[key] ?? DisplayConfig(key: key, productName: key) },
                set: { if self.config.displays[key] != nil { self.config.displays[key] = $0 } })
    }
}

extension Binding {
    func row<Item: Identifiable>(_ item: Item) -> Binding<Item> where Value == [Item] {
        Binding<Item>(get: { wrappedValue.first { $0.id == item.id } ?? item }, set: { value in
            guard let index = wrappedValue.firstIndex(where: { $0.id == item.id }) else { return }
            wrappedValue[index] = value
        })
    }
}

private struct DisplayDetail: View {
    @EnvironmentObject var state: AppState
    let key: String
    @State private var newCode = ""
    @State private var readResult: String?
    @State private var readWarning = false

    var body: some View {
        let binding = state.displayBinding(key)
        SettingsPage {
            DashboardCard(String(localized: "Display"), systemImage: "display") {
                LabeledContent("Name") {
                    TextField("Name", text: binding.customName, prompt: Text(binding.wrappedValue.productName))
                        .labelsHidden()
                }
                LabeledContent("Switching method",
                               value: binding.wrappedValue.inputProtocol == .gigabyte
                                   ? String(localized: "Gigabyte vendor command")
                                   : String(localized: "Standard DDC/CI (VCP 0x60)"))
            }
            DashboardCard(String(localized: "Inputs"), systemImage: "rectangle.connected.to.line.below") {
                ForEach(binding.wrappedValue.inputs) { input in
                    let row = binding.inputs.row(input)
                    HStack {
                        Toggle("Show \(input.name) in menu", isOn: Binding(get: { !row.wrappedValue.hidden }, set: { row.wrappedValue.hidden = !$0 }))
                            .labelsHidden().toggleStyle(.checkbox)
                        Text(InputNames.hex(input.code, protocol: binding.wrappedValue.inputProtocol ?? .mccs)).monospaced().foregroundStyle(EasyTokens.inkSecondary)
                        TextField("Input name", text: row.name).labelsHidden()
                        Button {
                            binding.wrappedValue.inputs.removeAll { $0.code == input.code }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(input.name)")
                    }
                }
                HStack {
                    TextField("Hex code, e.g. 12", text: $newCode).frame(width: 140)
                    Button("Add input") {
                        if let code = UInt16(newCode.replacingOccurrences(of: "0x", with: ""), radix: 16) {
                            state.addInput(code, to: key)
                            newCode = ""
                        }
                    }
                }
                Text("Checked inputs appear in the menu. To discover an input code, select the input on your monitor, then read its current input.")
                    .hint()
                HStack {
                    Button("Read current input") {
                        readWarning = false
                        readResult = String(localized: "Reading…")
                        // The reply's key: a twin arriving meanwhile moves this monitor to a port-qualified key.
                        state.readCurrentInput(of: key) { status, key in
                            readWarning = status == .failed || status == .refused
                            switch status {
                            case .input(let code):
                                let known = state.config.displays[key]?.inputs.contains { $0.code == code } ?? false
                                if !known { state.addInput(code, to: key) }
                                let hex = InputNames.hex(code, protocol: state.inputProtocol(of: key))
                                readResult = known ? String(localized: "Monitor reports \(hex)")
                                                   : String(localized: "Monitor reports \(hex) (added)")
                            case .refused: readResult = String(localized: "The monitor refused. Turn on DDC/CI in its on-screen menu.")
                            default: readResult = String(localized: "No reply. The display may be off, or DDC/CI is blocked by an adapter or dock.")
                            }
                        }
                    }
                    if let readResult {
                        Text(readResult).hint(warning: readWarning)
                    }
                }
            }
        }
    }
}

// MARK: Presets

private struct PresetsTab: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        SettingsPage {
            ForEach(state.config.presets) { preset in
                let row = $state.config.presets.row(preset)
                DashboardCard(String(localized: "Preset"), systemImage: "keyboard") {
                    HStack {
                        TextField("Name", text: row.name)
                        HotKeyRecorder(hotKey: row.hotKey)
                        Button {
                            state.config.presets.removeAll { $0.id == preset.id }
                        } label: { Image(systemName: "trash") }
                        .accessibilityLabel("Remove preset")
                        .buttonStyle(.borderless)
                    }
                    if let problem = state.hotKeyProblems[preset.id] {
                        Label(problem.message, systemImage: "exclamationmark.triangle")
                            .font(EasyTokens.hint).foregroundStyle(EasyTokens.warn)
                    }
                    ForEach(state.config.displays.values.sorted { $0.displayName < $1.displayName }, id: \.key) { display in
                        Picker(display.displayName, selection: Binding<UInt16?>(
                            get: { row.wrappedValue.targets[display.key] },
                            set: { row.wrappedValue.targets[display.key] = $0 })) {
                            Text("Don’t change").tag(UInt16?.none)
                            ForEach(display.inputs.filter { !$0.hidden || preset.targets[display.key] == $0.code }) { input in
                                Text(input.name).tag(UInt16?.some(input.code))
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Apply preset") { state.apply(preset) }
                    }
                }
            }
            Button("Add preset") {
                let number = (state.config.presets.count + 1).formatted(.number.locale(MetricFormat.appLocale))
                state.config.presets.append(Preset(name: String(localized: "Preset \(number)")))
            }
            Text("A preset switches several displays at once. Give it a global shortcut, e.g. ⌃⌥⌘M to bring every display back to the Mac.")
                .hint()
        }
    }
}

struct HotKeyRecorder: View {
    @EnvironmentObject var state: AppState
    @Binding var hotKey: HotKey?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 4) {
            Button(recording ? String(localized: "Press shortcut…") : (hotKey?.shownLabel ?? String(localized: "Record shortcut"))) {
                recording ? stop() : start()
            }
            .foregroundStyle(EasyTokens.inkSecondary)
            .frame(minWidth: 130, alignment: .trailing)
            if hotKey != nil && !recording {
                Button { hotKey = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear shortcut")
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        state.hotKeysPaused = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil } // Esc cancels
            if let key = HotKeyCenter.hotKey(from: event) {
                hotKey = key
                stop()
            }
            return nil
        }
        if monitor == nil { stop() }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { state.hotKeysPaused = false }
        recording = false
    }
}

// MARK: General

private struct GeneralTab: View {
    @EnvironmentObject var state: AppState
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var error: String?

    var body: some View {
        SettingsPage {
            DashboardCard(String(localized: "Startup"), systemImage: "power") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            error = nil
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                if let error { Text(error).foregroundStyle(EasyTokens.danger).font(.caption) }
            }
            DashboardCard(String(localized: "Updates"), systemImage: "arrow.triangle.2.circlepath") {
                UpdateSettings(AppServices.updater)
            }
            DashboardCard(String(localized: "About"), systemImage: "info.circle") {
                HStack(spacing: EasyTokens.space2) {
                    Button("About EasyDisplaySwitcher", action: AppServices.showAbout)
                    CopyDiagnosticsButton(fields: { AppServices.diagnosticsFields() })
                }
                Text("EasyDisplaySwitcher sends nothing about you. It only checks GitHub for updates.")
                    .hint()
            }
            DashboardCard(String(localized: "Configuration"), systemImage: "folder") {
                Button("Show in Finder") {
                    state.flushConfig()
                    NSWorkspace.shared.activateFileViewerSelecting([state.configFileURL])
                }
                Text("Enable DDC/CI in your monitor’s on-screen menu to allow input switching.")
                    .hint()
            }
        }
    }
}
