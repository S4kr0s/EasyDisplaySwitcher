import AppKit
import Carbon.HIToolbox
import Combine

enum DisplayStatus: Equatable {
    case reading
    case input(UInt16)
    case refused   // DDC null message: DDC/CI probably disabled in the monitor's OSD
    case failed

    var input: UInt16? {
        if case .input(let code) = self { return code }
        return nil
    }
}

struct LiveDisplay: Identifiable {
    /// The key this display has right now (see `DisplayKeys`).
    let key: String
    let device: any DisplayDevice
    var status: DisplayStatus
    var confirmed: DisplayStatus?
    var id: String { key }
    var entry: DisplayKeys.Entry { .init(key: key, baseKey: device.baseKey, port: device.port) }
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

    var debounce: TimeInterval = 0.3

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
            guard config != oldValue else { return }
            pendingSave = delayed(replacing: pendingSave) { state in
                state.writer?.write(state.config, flush: state.executor.debounce == 0)
            }
            if !hotKeysPaused, !config.presets.lazy.filter({ $0.hotKey != nil }).elementsEqual(
                oldValue.presets.lazy.filter { $0.hotKey != nil },
                by: { $0.id == $1.id && $0.hotKey?.combo == $1.hotKey?.combo }
            ) { registerHotKeys() }
        }
    }
    @Published var hotKeysPaused = false {
        didSet { if hotKeysPaused != oldValue { registerHotKeys() } }
    }
    /// Shortcut problems by preset id.
    @Published private(set) var hotKeyProblems: [UUID: HotKeyProblem] = [:]
    /// Short-lived feedback shown in the menu (e.g. after a hotkey fired).
    @Published var lastAction: String?
    @Published private(set) var showsLegacyLoginNotice: Bool

    private let source: any DisplaySource
    let configFileURL: URL
    private let writer: ConfigWriter?
    private var pendingSave: DispatchWorkItem?
    private var pendingRefresh: DispatchWorkItem?
    private let hotKeys: any HotKeyRegistering
    private let executor: DisplayExecutor
    private let defaults: UserDefaults
    private var isFirstLaunch: Bool
    private var probing: [String: String] = [:]
    /// Retry missing targets once, preserving the original codes, warning priority and switched ports.
    private var pendingRetry: (targets: [String: UInt16], switched: Set<String>, preset: String, ambiguous: [String],
                               summary: String, action: Int)?
    private var shownWarning: (message: String, severity: Int, action: Int)?
    private var actionSerial = 0
    private var clearMessage: DispatchWorkItem?
    /// How long a message stays in the panel (tests shorten it).
    var flashDuration: TimeInterval = 6
    /// Older requests may confirm a fallback, but only the latest can report a failure.
    private var switches: [String: (latest: Int, pending: Int)] = [:]
    /// Input codes from each MCCS display's capabilities string, or nil when it gave none (for Copy Diagnostics).
    private(set) var capabilityCodes: [String: [UInt16]?] = [:]
    private var refreshGeneration = 0
    /// First confirmed Mac input per monitor and protocol, including superseded scans.
    private var firstLaunchInputs: [String: DisplayStatus] = [:]
    private var changes: AnyCancellable?

    init(source: any DisplaySource = LiveDisplaySource(),
         store: ConfigStore = ConfigStore(),
         hotKeys: any HotKeyRegistering = HotKeyCenter.shared,
         executor: DisplayExecutor = .live,
         defaults: UserDefaults = .standard,
         notificationCenter: NotificationCenter = .default,
         workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         oldAppInstalled: Bool? = nil) {
        self.source = source
        configFileURL = store.fileURL
        self.hotKeys = hotKeys
        self.executor = executor
        self.defaults = defaults
        do {
            let saved = try store.load()
            isFirstLaunch = saved == nil
            let initial = saved ?? Config()
            config = initial
            writer = ConfigWriter(saved: initial, save: store.save)
        } catch {
            // Never overwrite a file that couldn't be read or backed up.
            DDCDevice.log.error("Couldn’t read the configuration: \(error.localizedDescription)")
            isFirstLaunch = false
            config = Config()
            writer = nil
        }
        showsLegacyLoginNotice = LegacyNotice.shouldShow(defaults: defaults, oldAppInstalled: oldAppInstalled ?? false)
        if oldAppInstalled == nil, !showsLegacyLoginNotice, !defaults.bool(forKey: LegacyNotice.dismissedKey) {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard LegacyNotice.oldAppInstalled() else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.showsLegacyLoginNotice = !self.defaults.bool(forKey: LegacyNotice.dismissedKey)
                }
            }
        }
        registerHotKeys()
        changes = notificationCenter.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: workspaceCenter.publisher(for: NSWorkspace.screensDidWakeNotification))
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.pendingRefresh = self.delayed(replacing: self.pendingRefresh) { $0.refresh() }
                }
            }
        refresh()
    }

    private func delayed(replacing old: DispatchWorkItem?, after delay: TimeInterval? = nil,
                         _ action: @escaping (AppState) -> Void) -> DispatchWorkItem {
        old?.cancel()
        let work = DispatchWorkItem { [weak self] in if let self { action(self) } }
        let interval = delay ?? executor.debounce
        if interval == 0 { work.perform() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work) }
        return work
    }

    func flushConfig() {
        pendingSave?.cancel()
        pendingSave = nil
        writer?.write(config, flush: true)
    }

    // MARK: Discovery

    /// Deliver only to a still-live owner. Never retain the state while the I2C bus is blocked.
    private func deliver<T>(_ apply: @escaping @MainActor (AppState, T) -> Void) -> (T) -> Void {
        { [weak self, main = executor.main] result in
            main { [weak self] in
                MainActor.assumeIsolated { if let self { apply(self, result) } }
            }
        }
    }

    private func runIO<T>(_ work: @escaping () -> T, then: @escaping @MainActor (AppState, T) -> Void) {
        let finish = deliver(then)
        executor.io { [weak self] in
            guard self != nil else { return }
            finish(work())
        }
    }

    func refresh() {
        pendingRefresh?.cancel()
        pendingRefresh = nil
        refreshGeneration += 1
        let generation = refreshGeneration
        runIO(source.scan) { state, scan in
            guard generation == state.refreshGeneration else { return }
            state.apply(scan: scan, generation: generation)
            state.runPendingRetry()
        }
    }

    private func apply(scan: DisplayScan, generation: Int) {
        let entries = DisplayKeys.assign(scan.devices.map { ($0.baseKey, $0.port) }, known: Set(config.displays.keys))
        // A twin may change keys. Only carry status across the same model, port and protocol.
        var next = config
        let devices = zip(entries, scan.devices).map { entry, device in
            let previous = currentDisplay(device)
            let same = previous.flatMap { $0.device.inputProtocol == device.inputProtocol ? $0 : nil }
            let display = LiveDisplay(key: entry.key, device: device, status: same?.status ?? .reading, confirmed: same?.confirmed)
            ensureConfig(for: display, formerKey: previous?.key, in: &next)
            return display
        }
        displays = devices
        inventory = scan.inventory
        if next != config { config = next }
        for display in devices where display.device.inputProtocol == .mccs && capabilityCodes[display.key] == nil {
            if probing[display.key] != display.device.port { probe(display) }
        }
        runIO({ devices.map { ($0, DisplayStatus($0.device.readInput())) } }) { state, results in
            state.applyReads(results, generation: generation)
        }
    }

    private func applyReads(_ results: [(LiveDisplay, DisplayStatus)], generation: Int) {
        var read: [String: DisplayStatus] = [:]
        for (display, status) in results {
            let device = display.device, key = display.key
            guard let current = currentDisplay(device), current.key == key,
                  current.device.inputProtocol == device.inputProtocol else { continue }
            // A superseded scan may have seen the Mac's input before the user switched away.
            let seed = device.flightKey + "|\(device.inputProtocol)"
            if isFirstLaunch, firstLaunchInputs[seed] == nil, case .input = status { firstLaunchInputs[seed] = status }
            read[key] = firstLaunchInputs[seed] ?? status
            record(status, for: current)
        }
        if isFirstLaunch, generation == refreshGeneration, !read.isEmpty || (results.isEmpty && displays.isEmpty) {
            seedDefaultPreset(from: read)
        }
    }

    private func currentDisplay(_ device: any DisplayDevice) -> LiveDisplay? {
        displays.first { $0.device.baseKey == device.baseKey && $0.device.port == device.port }
    }

    /// Keep a confirmed input across failed reads. During switches only update the fallback.
    private func record(_ status: DisplayStatus, for display: LiveDisplay, completing: Bool = false) {
        guard let index = displays.firstIndex(where: { $0.key == display.key }) else { return }
        let show = completing || switches[display.device.flightKey] == nil
        var next = display
        if show { next.status = status }
        if case .input = status { next.confirmed = status }
        else if show, display.confirmed?.input == nil { next.confirmed = status }
        if next.status != display.status || next.confirmed != display.confirmed { displays[index] = next }
    }

    /// `formerKey`: the key this monitor (same model and port) had before this scan.
    private func ensureConfig(for display: LiveDisplay, formerKey: String?, in config: inout Config) {
        let device = display.device
        let key = display.key
        let proto = device.inputProtocol
        let base = device.baseKey
        let name = key == base ? device.productName : "\(device.productName) (\(device.port))"
        // Legacy presets target the plain model, even when both twins are connected.
        if proto == .gigabyte, key != base { migrateToGigabyte(base, in: &config) }
        if config.displays[key] == nil {
            let model = config.displays[base]
            let previous = formerKey ?? (model?.port == device.port && model?.customName.isEmpty == false ? base : nil)
            if let previous, previous != key, var own = config.displays[previous] {
                // A custom name belongs to one monitor. Other twins inherit only the model's labels.
                own.key = key
                config.displays[key] = own
                config.displays[previous]?.customName = ""
            } else {
                let template = model.flatMap { proto == .mccs && $0.inputProtocol == .gigabyte ? nil : $0 }
                config.displays[key] = DisplayConfig(key: key, productName: name,
                    inputs: template?.inputs ?? InputNames.defaults(for: proto),
                    inputProtocol: template.map { $0.inputProtocol ?? .mccs } ?? proto)
            }
        }
        if config.displays[key]?.productName != name { config.displays[key]?.productName = name }
        if key == base, config.displays[key]?.port != device.port { config.displays[key]?.port = device.port }
        if proto == .gigabyte { migrateToGigabyte(key, in: &config) }
    }

    private func probe(_ display: LiveDisplay) {
        let key = display.key
        probing[key] = display.device.port
        runIO({ display.device.capabilities().map(DDCDevice.inputCodes(fromCapabilities:)) }) { state, codes in
            guard state.probing[key] == display.device.port else { return }
            state.probing[key] = nil
            guard let current = state.currentDisplay(display.device), current.key == key,
                  current.device.inputProtocol == .mccs, var saved = state.config.displays[key],
                  saved.inputProtocol != .gigabyte else { return }
            state.capabilityCodes[key] = .some(codes)
            var seen = Set(saved.inputs.map(\.code))
            let added = (codes ?? []).filter { seen.insert($0).inserted }
            guard !added.isEmpty else { return }
            // Analog/DVI codes often describe absent ports. Start those hidden.
            saved.inputs += added.map { InputLabel(code: $0, name: InputNames.name($0), hidden: $0 < 0x0F) }
            saved.inputs.sort { $0.code < $1.code }
            state.config.displays[key] = saved
        }
    }

    /// Migrate inputs and targets together. A failed vendor probe must never undo a positive one.
    private func migrateToGigabyte(_ key: String, in next: inout Config) {
        guard var display = next.displays[key], display.inputProtocol != .gigabyte else { return }
        display.inputProtocol = .gigabyte
        display.inputs = Self.gigabyteInputs(from: display.inputs)
        next.displays[key] = display
        for index in next.presets.indices {
            if let code = next.presets[index].targets[key] {
                next.presets[index].targets[key] = InputNames.gigabyteValue(forMCCS: code)
            }
        }
        // A retry still pending was planned with the MCCS codes the preset had when it was applied.
        if let code = pendingRetry?.targets[key] {
            pendingRetry?.targets[key] = InputNames.gigabyteValue(forMCCS: code)
        }
    }

    /// Gigabyte's inputs, keeping what the user set on the MCCS inputs they translate from: a name the user gave
    /// (not the generated one) and hiding (when every input that maps to it was hidden).
    static func gigabyteInputs(from old: [InputLabel]) -> [InputLabel] {
        InputNames.defaults(for: .gigabyte).map { input in
            var input = input
            let sources = old.filter { InputNames.gigabyteValue(forMCCS: $0.code) == input.code }
            if let renamed = sources.first(where: { $0.name != InputNames.name($0.code, protocol: .mccs) }) {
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
        preset.targets = read.compactMapValues(\.input)
        preset.hotKey = HotKey(keyCode: UInt32(kVK_ANSI_M), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘M")
        config.presets = [preset]
    }

    // MARK: Inputs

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

    private func switchInput(_ code: UInt16, on key: String, action: Int) {
        guard let index = displays.firstIndex(where: { $0.key == key }) else { return }
        let device = displays[index].device, flight = device.flightKey
        displays[index].status = .input(code)
        let serial = (switches[flight]?.latest ?? 0) + 1
        switches[flight] = (serial, (switches[flight]?.pending ?? 0) + 1)
        let finish = deliver { (state: AppState, result: (WriteResult, DDCReadResult?)) in
            state.finishSwitch(device, code: code, serial: serial, action: action, sent: result.0, reply: result.1)
        }
        executor.io { [weak self, after = executor.ioAfter] in
            guard self != nil else { return }
            let sent = device.writeInput(code)
            // A timed-out repeat already blocked the bus. Don't wait for another timeout.
            guard sent == .sent else { finish((sent, nil)); return }
            after(1.5) { [weak self] in
                guard self != nil else { return }
                finish((sent, device.readInput()))
            }
        }
    }

    private func finishSwitch(_ device: any DisplayDevice, code: UInt16, serial: Int, action: Int,
                              sent: WriteResult, reply: DDCReadResult?) {
        let flight = device.flightKey
        guard let active = switches[flight] else { return }
        let current = active.latest == serial
        switches[flight] = active.pending == 1 ? nil : (active.latest, active.pending - 1)
        guard let display = currentDisplay(device) else { return }
        let key = display.key
        // A new vendor protocol invalidates replies in the old codes.
        let valid = display.device.inputProtocol == device.inputProtocol ? reply : nil
        if case .value(let actual, _) = valid {
            record(.input(actual), for: display, completing: current)
        } else if current, sent == .failed {
            record(display.confirmed ?? .failed, for: display, completing: true)
        }
        guard current else { return }
        let outcome = SwitchOutcome.evaluate(requested: code, sent: sent != .failed, readBack: valid)
        DDCDevice.log.notice("Switch \(device.port, privacy: .public) to \(code, privacy: .public): \(String(describing: outcome), privacy: .public)")
        guard let message = outcome.message(display: displayName(key), requested: inputName(code, for: key),
                                            actual: { self.inputName($0, for: key) }) else { return }
        // Newer actions win. Within one preset, keep the most severe warning.
        if let shown = shownWarning, lastAction == shown.message,
           action < shown.action || (action == shown.action && outcome.severity < shown.severity) { return }
        flash(message)
        shownWarning = (message, outcome.severity, action)
    }

    func apply(_ preset: Preset) {
        pendingRetry = nil // a newer preset wins over an older one's retry
        actionSerial += 1
        let action = actionSerial
        let (found, ambiguousTargets, missing) = DisplayKeys.resolveAll(preset.targets, in: displays.map(\.entry))
        for (key, code) in found.sorted(by: { $0.key < $1.key }) { switchInput(code, on: key, action: action) }
        let ambiguous = ambiguousTargets.map(displayName)
        DDCDevice.log.notice("Applying preset \(preset.name): \(preset.targets.count, privacy: .public) targets, \(ambiguous.count, privacy: .public) ambiguous, \(missing.count, privacy: .public) missing")
        let summary = flashSummary(preset.name, ambiguous: ambiguous, missing: missing.keys)
        // Only this action or a newer one can replace the summary.
        shownWarning = (summary, Int.min, action)
        if !missing.isEmpty {
            let switched = Set(displays.filter { found[$0.key] != nil }.map { $0.device.flightKey })
            pendingRetry = (missing, switched, preset.name, ambiguous, summary, action)
            refresh()
        }
    }

    /// After re-scanning, retry only targets that resolve to a previously unswitched model and port.
    private func runPendingRetry() {
        guard let (missing, switched, name, ambiguous, summary, action) = pendingRetry else { return }
        pendingRetry = nil
        let resolved = DisplayKeys.resolveAll(missing, in: displays.map(\.entry))
        let alreadySwitched = Set(displays.filter { switched.contains($0.device.flightKey) }.map(\.key))
        let found = resolved.found.filter { !alreadySwitched.contains($0.key) }
        // The retry may replace its own summary, but never a switch warning.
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
        runIO({ DisplayStatus(device.readInput()) }) { state, status in
            guard let now = state.currentDisplay(device) else { completion(.failed, key); return }
            guard now.device.inputProtocol == device.inputProtocol else { completion(.failed, now.key); return }
            state.record(status, for: now)
            completion(status, now.key)
        }
    }

    private func flash(_ message: String) {
        lastAction = message
        clearMessage = delayed(replacing: clearMessage, after: flashDuration) { $0.lastAction = nil }
    }

    func dismissLegacyLoginNotice() {
        LegacyNotice.dismiss(defaults: defaults)
        showsLegacyLoginNotice = false
    }

    // MARK: Hotkeys

    private func registerHotKeys() {
        var problems: [UUID: HotKeyProblem] = [:]
        var seen: Set<HotKey.Combo> = []
        var bindings: [(HotKey, () -> Void)] = []
        var owners: [UUID] = []
        for preset in hotKeysPaused ? [] : config.presets {
            guard let hotKey = preset.hotKey else { continue }
            guard seen.insert(hotKey.combo).inserted else { problems[preset.id] = .duplicate; continue }
            let id = preset.id
            bindings.append((hotKey, { [weak self] in
                Task { @MainActor in
                    if let current = self?.config.presets.first(where: { $0.id == id }) { self?.apply(current) }
                }
            }))
            owners.append(id)
        }
        for index in hotKeys.register(bindings) where owners.indices.contains(index) {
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
