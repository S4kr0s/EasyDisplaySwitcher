import EasyKit
import EasyUpdater
import SwiftUI

struct MenuView: View {
    @EnvironmentObject var state: AppState
    let openSettings: () -> Void
    let maxBodyHeight: CGFloat?

    var body: some View {
        Panel("EasyDisplaySwitcher", settings: openSettings, quit: { NSApp.terminate(nil) },
              hostBacked: true, maxBodyHeight: maxBodyHeight) {
            HStack(spacing: EasyTokens.space2) {
                PanelUpdateButton(updater: AppServices.updater)
                Button("Refresh", systemImage: "arrow.clockwise", action: state.refresh)
                    .labelStyle(.iconOnly)
                    .help("Refresh displays")
            }
        } content: {
            if state.showsLegacyLoginNotice {
                LegacyLoginNotice()
            }
            if let message = state.inventory.message {
                Text(message)
                    .font(EasyTokens.hint)
                    .foregroundStyle(state.displays.isEmpty ? EasyTokens.inkSecondary : EasyTokens.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(state.displays) { display in
                DisplaySection(display: display)
            }
            if !state.config.presets.isEmpty {
                MenuSection(title: String(localized: "Presets"), symbol: "bolt") {
                    ForEach(state.config.presets) { preset in
                        MenuRow(title: preset.name, shortcut: preset.hotKey?.shownLabel) { state.apply(preset) }
                        if let problem = state.hotKeyProblems[preset.id] {
                            Text(problem.message)
                                .font(EasyTokens.hint).foregroundStyle(EasyTokens.warn)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if let message = state.lastAction {
                Text(message).font(EasyTokens.hint).foregroundStyle(EasyTokens.inkSecondary)
            }
        }
        .onAppear { state.refresh() }
    }
}

/// The old "Display Switcher" app's login item can't be moved to this bundle, so the user re-enables it here.
private struct LegacyLoginNotice: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: EasyTokens.space1) {
            Text("EasyDisplaySwitcher replaces Display Switcher. If you started Display Switcher at login, turn on Launch at login in Settings, and remove the old Display Switcher in System Settings → General → Login Items.")
                .font(EasyTokens.hint)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Login Items") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button("Dismiss", action: state.dismissLegacyLoginNotice)
            }
            .controlSize(.small)
        }
        .padding(EasyTokens.space2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EasyTokens.surfaceTile, in: RoundedRectangle(cornerRadius: EasyTokens.radiusMd))
    }
}

private struct DisplaySection: View {
    @EnvironmentObject var state: AppState
    let display: LiveDisplay

    private var current: UInt16? {
        if case .input(let code) = display.status { return code }
        return nil
    }

    var body: some View {
        let inputs = state.visibleInputs(for: display.id)
        MenuSection(title: state.displayConfig(display.id)?.displayName ?? display.device.productName,
                    symbol: "display") {
            // A method that doesn't report the input would always show the warning, for a problem the user can't fix.
            if display.status == .refused || display.status == .failed, state.inputProtocol(of: display.id).reportsInput {
                Text("This monitor doesn’t report its input. You can still send a switch command.")
                    .font(EasyTokens.hint).foregroundStyle(EasyTokens.warn)
                    .fixedSize(horizontal: false, vertical: true)
            } else if display.status == .reading {
                Text("Reading input…").font(EasyTokens.hint).foregroundStyle(EasyTokens.inkSecondary)
            }
            ForEach(inputs) { input in
                MenuRow(title: input.name, checked: current == input.code) {
                    state.setInput(input.code, on: display.id)
                }
            }
            if let current, !inputs.contains(where: { $0.code == current }) {
                let code = InputNames.hex(current, protocol: state.inputProtocol(of: display.id))
                MenuRow(title: "\(state.inputName(current, for: display.id)) (\(code))", checked: true) {}
                    .disabled(true)
            }
        }
    }
}

private struct MenuSection<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: EasyTokens.space1) {
            Label(title, systemImage: symbol)
                .font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EasyTokens.space2)
        .background(EasyTokens.surfaceTile, in: RoundedRectangle(cornerRadius: EasyTokens.radiusMd))
    }
}

private struct MenuRow: View {
    let title: String
    var checked = false
    var shortcut: String?
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: EasyTokens.space2) {
                Image(systemName: "checkmark")
                    .opacity(checked ? 1 : 0)
                    .accessibilityHidden(true)
                Text(title)
                Spacer()
                if let shortcut {
                    Text(shortcut).font(EasyTokens.label).foregroundStyle(EasyTokens.inkSecondary)
                }
            }
            .padding(.horizontal, EasyTokens.space2)
            .frame(minHeight: EasyTokens.rowHeight)
            .background(hovered && isEnabled ? EasyTokens.surfaceTileHover : .clear,
                        in: RoundedRectangle(cornerRadius: EasyTokens.radiusSm))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .onHover { hovered = $0 }
    }
}

/// Check for Updates… in the panel header (the right-click menu has it too). Hidden when updates aren't set up.
private struct PanelUpdateButton: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        if updater.isAvailable {
            Button("Check for Updates…", systemImage: "arrow.down.circle", action: updater.checkForUpdates)
                .labelStyle(.iconOnly)
                .help("Check for Updates…")
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
