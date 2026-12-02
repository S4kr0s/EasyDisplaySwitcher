import AppKit
import Carbon.HIToolbox
import Combine

enum DisplayStatus: Equatable {
    case reading
    case input(UInt16)
    case refused   // DDC null message: DDC/CI probably disabled in the monitor's OSD
    case failed
}

struct LiveDisplay: Identifiable {
    /// The key this display has right now (see `DisplayKeys`).
    let key: String
    let device: any DisplayDevice
    var status: DisplayStatus
    var id: String { key }
}

/// Why a preset's shortcut doesn't work.
enum HotKeyProblem: Equatable {
    /// Another preset already uses the same shortcut.
    case duplicate
    /// macOS refused to register it (reserved by the system). Carbon doesn't refuse a shortcut another app also
    /// registered, so conflicts with other apps can't be detected.
    case unavailable

    var message: String {
        switch self {
        case .duplicate: return String(localized: "Another preset already uses this shortcut.")
        case .unavailable: return String(localized: "macOS doesn’t allow this shortcut. Choose another one.")
        }
    }
}

/// Runs blocking display I/O and hops back to the main thread. Tests pass a synchronous one.
struct DisplayExecutor: @unchecked Sendable {
    var io: (@escaping () -> Void) -> Void
    var ioAfter: (TimeInterval, @escaping () -> Void) -> Void
    var main: (@escaping () -> Void) -> Void

    static let live = DisplayExecutor(
        io: { DDCDevice.queue.async(execute: $0) },
        ioAfter: { DDCDevice.queue.asyncAfter(deadline: .now() + $0, execute: $1) },
        main: { DispatchQueue.main.async(execute: $0) })
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published private(set) var displays: [LiveDisplay] = []
    @Published private(set) var inventory = DisplayInventory()
    @Published var config: Config {
        didSet {
            store.save(config)
            if config.presets != oldValue.presets { registerHotKeys() }
        }
    }
    @Published var hotKeysPaused = false {
        didSet { registerHotKeys() }
    }
    /// Shortcut problems by preset id.
    @Published private(set) var hotKeyProblems: [UUID: HotKeyProblem] = [:]
    /// Short-lived feedback shown in the menu (e.g. after a hotkey fired).
    @Published var lastAction: String?
    @Published private(set) var showsLegacyLoginNotice: Bool

    private let source: any DisplaySource
    private let store: ConfigStore
    private let hotKeys: any HotKeyRegistering
    private let executor: DisplayExecutor
    private let defaults: UserDefaults
    private var isFirstLaunch: Bool
    private var capabilityProbed: Set<String> = []
    /// Targets of the last applied preset that were missing, switched after the next scan (whichever refresh it is).
    /// A preset's missing targets, the model|port of the displays it switched, and its summary's other notes.
    /// `summary` is the panel message `apply` showed: the retry replaces only that, not a switch's own report.
    /// `action` is the preset's action, so retried switches rank their warnings with the rest of the preset.
    private var pendingRetry: (targets: [String: UInt16], switched: Set<String>, preset: String, ambiguous: [String],
                               summary: String, action: Int)?
    /// The last input each display reported, so a failed switch can go back to it without another I2C request.
    private var confirmedStatus: [String: DisplayStatus] = [:]
    /// The switch warning on show, its severity and the action it belongs to (see `report`).
    private var shownWarning: (message: String, severity: Int, action: Int)?
    /// Counts user actions (a switch from the panel, a preset): a warning only outranks results of its own action.
    private var actionSerial = 0
    private var flashSerial = 0
    /// How long a message stays in the panel (tests shorten it).
    var flashDuration: TimeInterval = 6
    /// Counts switch requests per monitor (model and port, see `flightKey`), so a failure only rolls back when no
    /// newer request owns the status.
    private var switchSerial: [String: Int] = [:]
    /// Switches per monitor (model and port) still waiting for their write or read-back; a scan's read doesn't
    /// overwrite them.
    private var switchesInFlight: [String: Int] = [:]
    /// Input codes from each MCCS display's capabilities string, or nil when it gave none (for Copy Diagnostics).
    private(set) var capabilityCodes: [String: [UInt16]?] = [:]
    private var refreshGeneration = 0
    /// First launch: the last input each monitor (model, port, protocol) reported, also from a read a newer scan
    /// superseded, so a newer read with no reply still seeds Back to Mac with it.
    private var firstLaunchInputs: [String: DisplayStatus] = [:]
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(source: any DisplaySource = LiveDisplaySource(),
         store: ConfigStore = ConfigStore(),
         hotKeys: any HotKeyRegistering = HotKeyCenter.shared,
         executor: DisplayExecutor = .live,
         defaults: UserDefaults = .standard,
         notificationCenter: NotificationCenter = .default,
         workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         oldAppInstalled: Bool = LegacyNotice.oldAppInstalled()) {
        self.source = source
        self.store = store
        self.hotKeys = hotKeys
        self.executor = executor
        self.defaults = defaults
        isFirstLaunch = !store.exists
        config = store.load()
        showsLegacyLoginNotice = LegacyNotice.shouldShow(defaults: defaults, oldAppInstalled: oldAppInstalled)
        registerHotKeys()
        // Plugging displays in or out, and waking from sleep, can change which displays answer.
        let onChange: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        observers.append((notificationCenter, notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil, using: onChange)))
        observers.append((workspaceCenter, workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil, using: onChange)))
        refresh()
    }

    deinit {
        for (center, token) in observers { center.removeObserver(token) }
    }

    // MARK: Discovery

    func refresh() {
        refreshGeneration += 1
        let generation = refreshGeneration
        let source = source
        let chosen = config.chosenProtocols
        executor.io {
            let scan = source.scan(chosen: chosen)
            self.executor.main {
                MainActor.assumeIsolated {
                    guard generation == self.refreshGeneration else { return }
                    self.apply(scan: scan, generation: generation)
                    self.runPendingRetry()
                }
            }
        }
    }

    private func apply(scan: DisplayScan, generation: Int) {
        let entries = DisplayKeys.assign(scan.devices.map { ($0.baseKey, $0.port) }, known: Set(config.displays.keys))
        // By model and port: a twin's key gains or loses its port when the other comes or goes, but it is the same
        // monitor (its status and the fallback for a failed switch go along). A monitor on another port, or another
        // model on this port, starts unread and doesn't inherit the old one's last input.
        var previous: [String: LiveDisplay] = [:]
        for display in displays { previous[Self.flightKey(display.device.baseKey, display.device.port)] = display }
        var confirmed: [String: DisplayStatus] = [:]
        var formerKeys: [String: String] = [:]
        displays = zip(entries, scan.devices).map { entry, device in
            let same = previous[Self.flightKey(device.baseKey, device.port)]
            if let same { formerKeys[entry.key] = same.key }
            // An input it reported in other codes (it now answers Gigabyte's probe) isn't one in its new codes.
            let carried = same.flatMap { $0.device.inputProtocol == device.inputProtocol ? $0 : nil }
            if let carried, let status = confirmedStatus[carried.key] { confirmed[entry.key] = status }
            return LiveDisplay(key: entry.key, device: device, status: carried?.status ?? .reading)
        }
        confirmedStatus = confirmed
        inventory = scan.inventory
        for display in displays { ensureConfig(for: display, formerKey: formerKeys[display.key]) }
        readInputs(of: displays.map { ($0.key, $0.device) }, generation: generation)
    }

    private func readInputs(of devices: [(String, any DisplayDevice)], generation: Int) {
        executor.io {
            var results: [(String, String, InputProtocol, DisplayStatus)] = []
            for (key, device) in devices {
                results.append((key, device.port, device.inputProtocol, DisplayStatus(device.readInput())))
            }
            self.executor.main {
                MainActor.assumeIsolated {
                    var read: [String: DisplayStatus] = [:]
                    for (key, port, proto, status) in results {
                        // A newer scan gave the key to an identical monitor on another port, or found that the
                        // monitor takes Gigabyte's codes: not a reply in the codes it now has.
                        guard let device = self.displays.first(where: { $0.key == key })?.device,
                              device.port == port, device.inputProtocol == proto else { continue }
                        read[key] = status
                        let seedKey = Self.flightKey(device.baseKey, port) + "|\(proto)"
                        // The first input read is the Mac's: a newer read may already see an input picked since.
                        if let earlier = self.firstLaunchInputs[seedKey] {
                            read[key] = earlier
                        } else if self.isFirstLaunch, case .input = status {
                            self.firstLaunchInputs[seedKey] = status
                        }
                        // Read before a switch of this monitor that is still under way (also one started under
                        // the key it had before a twin came or went): keep it as the fallback, show the switch.
                        // A read with no input in it (no reply) isn't a fallback: the last input stays.
                        if self.switchesInFlight[Self.flightKey(device.baseKey, port), default: 0] > 0 {
                            if case .input = status { self.confirmedStatus[key] = status }
                        } else { self.setStatus(status, for: key) }
                    }
                    // Seed from the displays this read is about; a stale read leaves it to the newer scan's.
                    // An empty read seeds an empty preset only while there is still nothing connected.
                    // A refresh requested since this scan may list other monitors (a twin re-keys this one): its
                    // read seeds instead.
                    if self.isFirstLaunch, generation == self.refreshGeneration,
                       !read.isEmpty || (results.isEmpty && self.displays.isEmpty) {
                        self.seedDefaultPreset(from: read)
                    }
                }
            }
        }
    }

    /// Switches count per model and port: a re-scan can add or drop the port in a twin's key, or give a key to
    /// an identical monitor on another port.
    private static func flightKey(_ model: String, _ port: String) -> String { "\(model)|\(port)" }

    private func setStatus(_ status: DisplayStatus, for key: String) {
        guard let index = displays.firstIndex(where: { $0.key == key }) else { return }
        displays[index].status = status
        // The fallback for a failed switch is the last input the monitor reported: a read without one (no reply,
        // refused) only replaces another such read.
        if case .input = status { confirmedStatus[key] = status; return }
        if case .input = confirmedStatus[key] { return }
        confirmedStatus[key] = status
    }

    /// `formerKey`: the key this monitor (same model and port) had before this scan.
    private func ensureConfig(for display: LiveDisplay, formerKey: String? = nil) {
        let device = display.device
        let key = display.key
        let proto = device.inputProtocol
        // A plain model key is what legacy presets target, and it resolves to whichever unit of the model is
        // connected: it needs Gigabyte's values as soon as any unit of the model answers the vendor probe.
        if proto == .gigabyte, key != device.baseKey, let base = config.displays[device.baseKey],
           base.inputProtocol != .gigabyte {
            migrateToGigabyte(device.baseKey)
        }
        let name = key == device.baseKey ? device.productName : "\(device.productName) (\(device.port))"
        // The product name is the app's own (from the monitor, or a fallback in the app's language), not the
        // user's: it follows the monitor and the language. A user's name is `customName`.
        if config.displays[key] != nil, config.displays[key]?.productName != name {
            config.displays[key]?.productName = name
        }
        if config.displays[key] == nil {
            // At launch, no scan of this run saw the monitor alone: the model record's last port says which twin
            // it was.
            let formerKey = formerKey ?? config.displays[device.baseKey].flatMap {
                key != device.baseKey && $0.port == device.port && !$0.customName.isEmpty ? device.baseKey : nil
            }
            if let formerKey, formerKey != key, var own = config.displays[formerKey] {
                // The same monitor under a new key (its twin came or went) keeps its own settings, name included.
                own.key = key
                own.productName = name
                config.displays[key] = own
                // The name went with the monitor: the old record stays only as the model's template.
                config.displays[formerKey]?.customName = ""
            } else {
                // An identical twin starts from the saved settings of its model, so renamed inputs carry over. A
                // saved record without a protocol is from before Gigabyte support: its codes are MCCS.
                // A Gigabyte template doesn't fit a unit whose vendor probe failed this scan: it writes MCCS codes
                // (it moves to Gigabyte's once its probe answers).
                let template = key == device.baseKey ? nil : config.displays[device.baseKey]
                    .flatMap { proto == .mccs && $0.inputProtocol == .gigabyte ? nil : $0 }
                config.displays[key] = DisplayConfig(
                    key: key, productName: name,
                    inputs: template?.inputs ?? InputNames.defaults(for: proto),
                    inputProtocol: template.map { $0.inputProtocol ?? .mccs } ?? proto)
            }
        }
        if key == device.baseKey, config.displays[key]?.port != device.port {
            config.displays[key]?.port = device.port
        }
        // Also for a twin whose template was saved before its model answered Gigabyte's probe.
        if proto == .gigabyte, config.displays[key]?.inputProtocol != .gigabyte {
            migrateToGigabyte(key)
        }
        guard proto == .mccs, !capabilityProbed.contains(key) else { return }
        capabilityProbed.insert(key)
        executor.io {
            let caps = device.capabilities()
            let codes = caps.map(DDCDevice.inputCodes(fromCapabilities:))
            // Legacy analog/DVI codes are often listed by monitors that don't have those ports: start them hidden.
            self.executor.main {
                MainActor.assumeIsolated {
                    self.capabilityCodes[key] = .some(codes)
                    // The user may have picked LG's method meanwhile: these are standard codes.
                    guard self.inputProtocol(of: key) == .mccs else { return }
                    codes?.forEach { self.addInput($0, to: key, hidden: $0 < 0x0F) }
                }
            }
        }
    }

    /// A display first configured with MCCS codes turned out to need Gigabyte's vendor command:
    /// swap its input list and translate preset targets. Never downgrades automatically, since a
    /// failed vendor probe may just be a busy bus.
    private func migrateToGigabyte(_ key: String) {
        // A target with no Gigabyte value is dropped: an MCCS code sent as a Gigabyte value would pick another port.
        switchProtocol(of: key, to: .gigabyte, target: { InputNames.translate($0, from: .mccs, to: .gigabyte) }) {
            $0.inputs = Self.inputs(from: $0.inputs, was: .mccs, now: .gigabyte)
        }
    }

    /// Moves a display to another protocol in one assignment, so one save: a quit between the protocol flag and the
    /// presets would leave targets in the old codes that a later launch, seeing the flag, would send in the new
    /// ones. `target` translates a preset target (nil drops it); `edit` swaps the display's other settings.
    private func switchProtocol(of key: String, to proto: InputProtocol, target: (UInt16) -> UInt16?,
                                edit: (inout DisplayConfig) -> Void) {
        guard var display = config.displays[key] else { return }
        display.inputProtocol = proto
        edit(&display)
        var next = config
        next.displays[key] = display
        for index in next.presets.indices {
            if let code = next.presets[index].targets[key] { next.presets[index].targets[key] = target(code) }
        }
        config = next
        // A retry still pending was planned with the codes the preset had when it was applied.
        if let code = pendingRetry?.targets[key] { pendingRetry?.targets[key] = target(code) }
    }

    /// The user picked another switching method in Settings (standard or LG's; Gigabyte's is detected, never
    /// picked). Swaps the input list for the new method's, translates preset targets of the ports that map one to
    /// one, and scans again so the monitor is talked to the new way.
    func setInputProtocol(_ proto: InputProtocol, for key: String) {
        let old = inputProtocol(of: key)
        guard proto != old, proto != .gigabyte, old != .gigabyte, config.displays[key] != nil else { return }
        switchProtocol(of: key, to: proto, target: { InputNames.translate($0, from: old, to: proto) ?? $0 }) { display in
            display.inputs = Self.inputs(from: display.inputs, was: old, now: proto)
        }
        refresh()
    }

    /// Standard and LG keep an existing label with the same code. Otherwise a renamed port keeps its name,
    /// and the input is hidden when every input it translates from was.
    static func inputs(from old: [InputLabel], was oldProto: InputProtocol, now proto: InputProtocol) -> [InputLabel] {
        InputNames.defaults(for: proto).map { input in
            if proto != .gigabyte, let same = old.first(where: { $0.code == input.code }) { return same }
            var input = input
            let sources = old.filter { InputNames.translate($0.code, from: oldProto, to: proto) == input.code }
            if let renamed = sources.first(where: { $0.name != InputNames.name($0.code, protocol: oldProto) }) {
                input.name = renamed.name
            }
            if !sources.isEmpty, sources.allSatisfy(\.hidden) { input.hidden = true }
            return input
        }
    }

    /// First run: a "Back to Mac" preset with the inputs the displays reported (`read`), bound to ⌃⌥⌘M. Not the
    /// panel's status: an input picked before the first read is back shows there before the monitor confirms it.
    private func seedDefaultPreset(from read: [String: DisplayStatus]) {
        isFirstLaunch = false
        firstLaunchInputs = [:]
        guard config.presets.isEmpty else { return }
        var preset = Preset(name: String(localized: "Back to Mac"))
        for (key, status) in read {
            if case .input(let code) = status { preset.targets[key] = code }
        }
        preset.hotKey = HotKey(keyCode: UInt32(kVK_ANSI_M), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘M")
        config.presets = [preset]
    }

    // MARK: Inputs

    var configFileURL: URL { store.fileURL }

    func displayConfig(_ key: String) -> DisplayConfig? { config.displays[key] }

    func displayName(_ key: String) -> String {
        config.displays[key]?.displayName ?? displays.first { $0.key == key }?.device.productName ?? key
    }

    func visibleInputs(for key: String) -> [InputLabel] {
        config.displays[key]?.inputs.filter { !$0.hidden } ?? []
    }

    func inputProtocol(of key: String) -> InputProtocol {
        config.displays[key]?.inputProtocol ?? .mccs
    }

    func inputName(_ code: UInt16, for key: String) -> String {
        config.displays[key]?.inputs.first { $0.code == code }?.name ?? InputNames.name(code, protocol: inputProtocol(of: key))
    }

    func addInput(_ code: UInt16, to key: String, name: String? = nil, hidden: Bool = false) {
        guard var display = config.displays[key], !display.inputs.contains(where: { $0.code == code }) else { return }
        display.inputs.append(InputLabel(code: code, name: name ?? InputNames.name(code, protocol: display.inputProtocol ?? .mccs), hidden: hidden))
        display.inputs.sort { $0.code < $1.code }
        config.displays[key] = display
    }

    /// Switches one live display and reports what happened in the panel: a new action, so its result may
    /// replace any earlier warning.
    func setInput(_ code: UInt16, on key: String) {
        actionSerial += 1
        switchInput(code, on: key, action: actionSerial)
    }

    /// The key the monitor of this model on `port` has now: a re-scan adds or drops the port in a twin's key.
    private func currentKey(model base: String, port: String) -> String? {
        displays.first { $0.device.baseKey == base && $0.device.port == port }?.key
    }

    private func switchInput(_ code: UInt16, on key: String, action: Int) {
        guard let device = displays.first(where: { $0.key == key })?.device else { return }
        if let index = displays.firstIndex(where: { $0.key == key }) { displays[index].status = .input(code) }
        let port = device.port, base = device.baseKey, flight = Self.flightKey(base, port)
        let proto = device.inputProtocol
        let serial = (switchSerial[flight] ?? 0) + 1
        switchSerial[flight] = serial
        switchesInFlight[flight, default: 0] += 1
        // A newer switch of the same display owns its status and report; an older one only finishes.
        let finish = { () -> Bool in
            self.switchesInFlight[flight, default: 1] -= 1
            return self.switchSerial[flight] == serial
        }
        executor.io {
            let sent = device.writeInput(code)
            guard sent != .failed else {
                self.executor.main {
                    MainActor.assumeIsolated {
                        // The last input the monitor reported, not the status from before this call: with two
                        // quick switches that both fail, that would be the first, optimistic one. No read-back:
                        // the failed write may have been an I2C timeout already.
                        let current = finish()
                        if current, let now = self.currentKey(model: base, port: port) {
                            self.setStatus(self.confirmedStatus[now] ?? .failed, for: now)
                        }
                        guard current else { return }
                        self.report(.sendFailed, code: code, model: base, port: port, action: action)
                    }
                }
                return
            }
            // The port stopped answering mid-switch (often the monitor leaving this Mac): a read-back would only
            // time out again and hold the shared DDC queue, so the switch stays unconfirmed.
            if sent == .sentThenSilent {
                self.executor.main {
                    MainActor.assumeIsolated {
                        guard finish() else { return }
                        self.report(.unconfirmed, code: code, model: base, port: port, action: action)
                    }
                }
                return
            }
            // Monitors silently ignore switches to codes they don't use (or inputs with no signal), so read back.
            self.executor.ioAfter(1.5) {
                var result = device.readInput()
                self.executor.main {
                    MainActor.assumeIsolated {
                        let current = finish()
                        // A newer scan found that the monitor takes Gigabyte's codes: a reply in the old codes
                        // says nothing about the input it is on now, so the switch stays unconfirmed.
                        if let now = self.currentKey(model: base, port: port),
                           self.displays.first(where: { $0.key == now })?.device.inputProtocol != proto {
                            result = .failed
                        }
                        if case .value(let actual, _) = result, let now = self.currentKey(model: base, port: port) {
                            if current || self.switchesInFlight[flight, default: 0] == 0 {
                                self.setStatus(.input(actual), for: now)
                            } else {
                                // What an older switch reached is the fallback for a newer one that fails.
                                self.confirmedStatus[now] = .input(actual)
                            }
                        }
                        guard current else { return }
                        self.report(SwitchOutcome.evaluate(requested: code, sent: true, readBack: result), code: code, model: base, port: port,
                                    action: action)
                    }
                }
            }
        }
    }

    /// Reports a switch of the monitor on `port`, under the key it has now: when its identical twin is unplugged
    /// mid-switch, its key loses the port. Nothing is shown when that model is no longer on that port.
    private func report(_ outcome: SwitchOutcome, code: UInt16, model base: String, port: String, action: Int) {
        DDCDevice.log.notice("Switch \(port, privacy: .public) to \(code, privacy: .public): \(String(describing: outcome), privacy: .public)")
        guard let key = displays.first(where: { $0.device.baseKey == base && $0.device.port == port })?.key else { return }
        // A method that doesn't report the input would end every switch unconfirmed and say so. A model that does
        // answer still gets "switched" or "didn't switch".
        if outcome == .unconfirmed, !inputProtocol(of: key).reportsInput { return }
        guard let message = outcome.message(display: displayName(key), requested: inputName(code, for: key),
                                            actual: { self.inputName($0, for: key) }) else { return }
        // While a warning is on show, a late result of an older action doesn't replace it, and within one action
        // (a preset) a milder result of another display doesn't hide a worse one. A newer action's result always
        // shows.
        if let shown = shownWarning, lastAction == shown.message,
           action < shown.action || (action == shown.action && outcome.severity < shown.severity) { return }
        flash(message)
        shownWarning = (message, outcome.severity, action)
    }

    func apply(_ preset: Preset) {
        pendingRetry = nil // a newer preset wins over an older one's retry
        actionSerial += 1
        let action = actionSerial
        let entries = displays.map { DisplayKeys.Entry(key: $0.key, baseKey: $0.device.baseKey, port: $0.device.port) }
        let (found, ambiguousTargets, missing) = DisplayKeys.resolveAll(preset.targets, in: entries)
        for (key, code) in found.sorted(by: { $0.key < $1.key }) { switchInput(code, on: key, action: action) }
        let ambiguous = ambiguousTargets.map(displayName)
        DDCDevice.log.notice("Applying preset \(preset.name): \(preset.targets.count, privacy: .public) targets, \(ambiguous.count, privacy: .public) ambiguous, \(missing.count, privacy: .public) missing")
        let summary = flashSummary(preset.name, ambiguous: ambiguous, missing: missing.keys)
        // The summary is this action's result: an older action's late warning doesn't replace it, this action's
        // own display results do.
        shownWarning = (summary, Int.min, action)
        // After the summary, so a retried display's own result (sent, ignored, failed) replaces it.
        if !missing.isEmpty {
            // By model and port: after a re-scan another twin can carry the key a switched display had, and
            // another model can sit on its port.
            let switched = Set(displays.filter { found[$0.key] != nil }.map { Self.flightKey($0.device.baseKey, $0.device.port) })
            pendingRetry = (missing, switched, preset.name, ambiguous, summary, action)
            refresh()
        }
    }

    /// After a re-scan (the one `apply` starts, or any newer refresh): switches the missing targets that now resolve
    /// to exactly one display (model and port) that wasn't switched already, through `switchInput`, so send failures and ignored
    /// switches are reported like any other.
    private func runPendingRetry() {
        guard let (missing, switched, name, ambiguous, summary, action) = pendingRetry else { return }
        pendingRetry = nil
        let entries = displays.map { DisplayKeys.Entry(key: $0.key, baseKey: $0.device.baseKey, port: $0.device.port) }
        let resolved = DisplayKeys.resolveAll(missing, in: entries)
        let found = resolved.found.filter { key, _ in
            guard let entry = entries.first(where: { $0.key == key }) else { return false }
            return !switched.contains(Self.flightKey(entry.baseKey, entry.port))
        }
        // Before the switches, so a retried display's own result (sent, ignored, failed) replaces it. Twins found
        // by the retry replace "not found" with the request to assign the preset again.
        if !found.isEmpty || !resolved.ambiguous.isEmpty, lastAction == nil || lastAction == summary {
            let message = flashSummary(name, ambiguous: ambiguous + resolved.ambiguous.map(displayName),
                                       missing: resolved.missing.keys)
            shownWarning = (message, Int.min, action)
        }
        for (key, code) in found.sorted(by: { $0.key < $1.key }) { switchInput(code, on: key, action: action) }
    }

    @discardableResult
    private func flashSummary(_ preset: String, ambiguous: [String], missing: some Collection<String>) -> String {
        var notes: [String] = []
        if !ambiguous.isEmpty {
            notes.append(String(localized: "two identical displays, assign this preset again: \(ambiguous.joined(separator: ", "))"))
        }
        if !missing.isEmpty {
            notes.append(String(localized: "not found: \(missing.sorted().map(displayName).joined(separator: ", "))"))
        }
        let message = notes.isEmpty ? String(localized: "Applied “\(preset)”")
                                    : String(localized: "Applied “\(preset)” (\(notes.joined(separator: "; ")))")
        flash(message)
        return message
    }

    /// Reads the current input of one display (used by Settings to discover input codes).
    /// `completion` gets the key the monitor has when the reply lands: a twin coming or going changes it.
    func readCurrentInput(of key: String, completion: @escaping (DisplayStatus, _ key: String) -> Void) {
        guard let device = displays.first(where: { $0.key == key })?.device else { completion(.failed, key); return }
        let port = device.port, base = device.baseKey, proto = device.inputProtocol
        executor.io {
            let status = DisplayStatus(device.readInput())
            self.executor.main {
                MainActor.assumeIsolated {
                    // By model and port: a re-scan can add or drop the port in a twin's key (the reply is still
                    // this monitor's), or give the key to an identical monitor on another port (it isn't).
                    guard let now = self.currentKey(model: base, port: port) else { completion(.failed, key); return }
                    // A re-scan found that the monitor takes Gigabyte's codes: an MCCS reply would be saved as one.
                    guard self.displays.first(where: { $0.key == now })?.device.inputProtocol == proto else {
                        completion(.failed, now); return
                    }
                    // A switch in flight owns the panel: this reply only becomes its fallback, as in `readInputs`.
                    if self.switchesInFlight[Self.flightKey(base, port), default: 0] > 0 {
                        if case .input = status { self.confirmedStatus[now] = status }
                    } else {
                        self.setStatus(status, for: now)
                    }
                    completion(status, now)
                }
            }
        }
    }

    private func flash(_ message: String) {
        lastAction = message
        // By serial, not text: the same message flashed again gets its own six seconds.
        flashSerial += 1
        let serial = flashSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + flashDuration) { [weak self] in
            if self?.flashSerial == serial { self?.lastAction = nil }
        }
    }

    // MARK: Legacy login item

    func dismissLegacyLoginNotice() {
        LegacyNotice.dismiss(defaults: defaults)
        showsLegacyLoginNotice = false
    }

    // MARK: Hotkeys

    private func registerHotKeys() {
        guard !hotKeysPaused else {
            _ = hotKeys.register([])
            hotKeyProblems = [:]
            return
        }
        var problems: [UUID: HotKeyProblem] = [:]
        var seen: Set<HotKey.Combo> = []
        var bindings: [(HotKey, () -> Void)] = []
        var owners: [UUID] = []
        for preset in config.presets {
            guard let hotKey = preset.hotKey else { continue }
            guard seen.insert(hotKey.combo).inserted else { problems[preset.id] = .duplicate; continue }
            let id = preset.id
            bindings.append((hotKey, {
                Task { @MainActor in
                    let state = AppState.shared
                    if let current = state.config.presets.first(where: { $0.id == id }) { state.apply(current) }
                }
            }))
            owners.append(id)
        }
        for index in hotKeys.register(bindings) where index < owners.count {
            problems[owners[index]] = .unavailable
        }
        hotKeyProblems = problems
    }
}

extension DisplayStatus {
    init(_ result: DDCReadResult) {
        switch result {
        case .value(let current, _): self = .input(current)
        case .refused: self = .refused
        case .failed: self = .failed
        }
    }
}
