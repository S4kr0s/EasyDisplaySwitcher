import AppKit
import Carbon.HIToolbox
import Combine

enum DisplayStatus: Equatable {
    case reading, input(UInt16), refused, failed
    var input: UInt16? { if case .input(let c) = self { c } else { nil } }
    init(_ result: DDCReadResult) {
        switch result { case .value(let c, _): self = .input(c); case .refused: self = .refused; case .failed: self = .failed }
    }
}

struct LiveDisplay: Identifiable {
    let key: String, device: any DisplayDevice
    var status: DisplayStatus, confirmed: DisplayStatus?
    var id: String { key }
    var entry: DisplayKeys.Entry { .init(key: key, baseKey: device.baseKey, port: device.port) }
}

enum HotKeyProblem: Equatable {
    case duplicate, unavailable
    var message: String {
        self == .duplicate ? String(localized: "Another preset already uses this shortcut.")
                           : String(localized: "macOS doesn’t allow this shortcut. Choose another one.")
    }
}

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
    static private(set) var isSharedLoaded = false
    static let shared: AppState = { isSharedLoaded = true; return AppState() }()

    @Published private(set) var displays: [LiveDisplay] = []
    @Published private(set) var inventory = DisplayInventory()
    @Published var config: Config {
        didSet {
            guard config != oldValue else { return }
            pendingSave = delayed(replacing: pendingSave) { $0.writer?.write($0.config, flush: $0.executor.debounce == 0) }
            if !hotKeysPaused, !config.presets.lazy.filter({ $0.hotKey != nil }).elementsEqual(
                oldValue.presets.lazy.filter { $0.hotKey != nil },
                by: { $0.id == $1.id && $0.hotKey?.combo == $1.hotKey?.combo }) { registerHotKeys() }
        }
    }
    @Published var hotKeysPaused = false { didSet { if hotKeysPaused != oldValue { registerHotKeys() } } }
    @Published private(set) var hotKeyProblems: [UUID: HotKeyProblem] = [:]
    @Published var lastAction: String?
    @Published private(set) var showsLegacyLoginNotice: Bool

    let configFileURL: URL
    var flashDuration: TimeInterval = 6
    private(set) var capabilityCodes: [String: [UInt16]?] = [:]

    private let source: any DisplaySource, writer: ConfigWriter?, hotKeys: any HotKeyRegistering
    private let executor: DisplayExecutor, defaults: UserDefaults
    private var pendingSave: DispatchWorkItem?, pendingRefresh: DispatchWorkItem?, clearMessage: DispatchWorkItem?
    private var isFirstLaunch: Bool, probing: [String: String] = [:], actionSerial = 0, refreshGeneration = 0
    private var pendingRetry: (targets: [String: UInt16], switched: Set<String>, preset: String, ambiguous: [String], summary: String, action: Int)?
    private var shownWarning: (message: String, severity: Int, action: Int)?
    private var switches: [String: (latest: Int, pending: Int)] = [:]
    private var firstLaunchInputs: [String: DisplayStatus] = [:], changes: AnyCancellable?

    init(source: any DisplaySource = LiveDisplaySource(), store: ConfigStore = ConfigStore(),
         hotKeys: any HotKeyRegistering = HotKeyCenter.shared, executor: DisplayExecutor = .live,
         defaults: UserDefaults = .standard, notificationCenter: NotificationCenter = .default,
         workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter, oldAppInstalled: Bool? = nil) {
        self.source = source; configFileURL = store.fileURL; self.hotKeys = hotKeys
        self.executor = executor; self.defaults = defaults
        do {
            let saved = try store.load(); isFirstLaunch = saved == nil
            let initial = saved ?? Config(); config = initial
            writer = ConfigWriter(saved: initial, save: store.save)
        } catch {
            DDCDevice.log.error("Couldn’t read the configuration: \(error.localizedDescription)")
            isFirstLaunch = false; config = Config(); writer = nil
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
                Task { @MainActor in guard let self else { return }; self.pendingRefresh = self.delayed(replacing: self.pendingRefresh) { $0.refresh() } }
            }
        refresh()
    }

    deinit { pendingSave?.cancel(); pendingRefresh?.cancel(); clearMessage?.cancel() }

    private func delayed(replacing old: DispatchWorkItem?, after delay: TimeInterval? = nil, _ action: @escaping (AppState) -> Void) -> DispatchWorkItem {
        old?.cancel()
        let work = DispatchWorkItem { [weak self] in if let self { action(self) } }, interval = delay ?? executor.debounce
        if interval == 0 { work.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work) }
        return work
    }

    func flushConfig() { pendingSave?.cancel(); pendingSave = nil; writer?.write(config, flush: true) }

    private func deliver<T>(_ apply: @escaping @MainActor (AppState, T) -> Void) -> (T) -> Void {
        { [weak self, main = executor.main] result in main { [weak self] in MainActor.assumeIsolated { if let self { apply(self, result) } } } }
    }

    private func runIO<T>(_ work: @escaping () -> T, then: @escaping @MainActor (AppState, T) -> Void) {
        let finish = deliver(then); executor.io { [weak self] in guard self != nil else { return }; finish(work()) }
    }

    func refresh() {
        pendingRefresh?.cancel(); pendingRefresh = nil
        refreshGeneration += 1; let gen = refreshGeneration, source = source, chosen = config.chosenProtocols
        runIO({ source.scan(chosen: chosen) }) { state, scan in
            guard gen == state.refreshGeneration else { return }
            state.apply(scan: scan, generation: gen); state.runPendingRetry()
        }
    }

    private func apply(scan: DisplayScan, generation: Int) {
        let entries = DisplayKeys.assign(scan.devices.map { ($0.baseKey, $0.port) }, known: Set(config.displays.keys))
        var next = config
        let devices = zip(entries, scan.devices).map { entry, device in
            let prev = currentDisplay(device), same = prev.flatMap { $0.device.inputProtocol == device.inputProtocol ? $0 : nil }
            let d = LiveDisplay(key: entry.key, device: device, status: same?.status ?? .reading, confirmed: same?.confirmed)
            ensureConfig(for: d, formerKey: prev?.key, in: &next); return d
        }
        displays = devices; inventory = scan.inventory
        if next != config { config = next }
        for d in devices where d.device.inputProtocol == .mccs && capabilityCodes[d.key] == nil && probing[d.key] != d.device.port { probe(d) }
        runIO({ devices.map { ($0, DisplayStatus($0.device.readInput())) } }) { $0.applyReads($1, generation: generation) }
    }

    private func applyReads(_ results: [(LiveDisplay, DisplayStatus)], generation: Int) {
        var read: [String: DisplayStatus] = [:]
        for (display, status) in results {
            let dev = display.device, key = display.key
            guard let cur = currentDisplay(dev), cur.key == key, cur.device.inputProtocol == dev.inputProtocol else { continue }
            let seed = dev.flightKey + "|\(dev.inputProtocol)"
            if isFirstLaunch, firstLaunchInputs[seed] == nil, case .input = status { firstLaunchInputs[seed] = status }
            read[key] = firstLaunchInputs[seed] ?? status; record(status, for: cur)
        }
        if isFirstLaunch, generation == refreshGeneration, !read.isEmpty || (results.isEmpty && displays.isEmpty) { seedDefaultPreset(from: read) }
    }

    private func currentDisplay(_ device: any DisplayDevice) -> LiveDisplay? {
        displays.first { $0.device.baseKey == device.baseKey && $0.device.port == device.port }
    }

    private func record(_ status: DisplayStatus, for display: LiveDisplay, completing: Bool = false) {
        guard let i = displays.firstIndex(where: { $0.key == display.key }) else { return }
        let cur = displays[i], show = completing || switches[cur.device.flightKey] == nil
        var next = cur
        if show { next.status = status }
        if case .input = status { next.confirmed = status } else if show, cur.confirmed?.input == nil { next.confirmed = status }
        if next.status != cur.status || next.confirmed != cur.confirmed { displays[i] = next }
    }

    private func ensureConfig(for display: LiveDisplay, formerKey: String?, in config: inout Config) {
        let dev = display.device, key = display.key, proto = dev.inputProtocol, base = dev.baseKey
        let name = key == base ? dev.productName : "\(dev.productName) (\(dev.port))"
        if proto == .gigabyte, key != base { migrateToGigabyte(base, in: &config) }
        if config.displays[key] == nil {
            let model = config.displays[base]
            let prev = formerKey ?? (model?.port == dev.port && model?.customName.isEmpty == false ? base : nil)
            if let prev, prev != key, var own = config.displays[prev] {
                own.key = key; config.displays[key] = own; config.displays[prev]?.customName = ""
            } else {
                let tmpl = model.flatMap { proto == .mccs && $0.inputProtocol == .gigabyte ? nil : $0 }
                config.displays[key] = DisplayConfig(key: key, productName: name,
                    inputs: tmpl?.inputs ?? InputNames.defaults(for: proto), inputProtocol: tmpl.map { $0.inputProtocol ?? .mccs } ?? proto)
            }
        }
        if config.displays[key]?.productName != name { config.displays[key]?.productName = name }
        if key == base, config.displays[key]?.port != dev.port { config.displays[key]?.port = dev.port }
        if proto == .gigabyte { migrateToGigabyte(key, in: &config) }
    }

    private func probe(_ display: LiveDisplay) {
        let key = display.key; probing[key] = display.device.port
        runIO({ display.device.capabilities().map(DDCDevice.inputCodes(fromCapabilities:)) }) { state, codes in
            guard state.probing[key] == display.device.port else { return }
            state.probing[key] = nil
            guard let cur = state.currentDisplay(display.device), cur.key == key, cur.device.inputProtocol == .mccs,
                  var saved = state.config.displays[key], (saved.inputProtocol ?? .mccs) == .mccs else { return }
            state.capabilityCodes[key] = .some(codes)
            var seen = Set(saved.inputs.map(\.code))
            let added = (codes ?? []).filter { seen.insert($0).inserted }
            guard !added.isEmpty else { return }
            saved.inputs += added.map { InputLabel(code: $0, name: InputNames.name($0), hidden: $0 < 0x0F) }
            saved.inputs.sort { $0.code < $1.code }; state.config.displays[key] = saved
        }
    }

    private func migrateToGigabyte(_ key: String, in next: inout Config) {
        guard let d = next.displays[key], d.inputProtocol != .gigabyte else { return }
        let old = d.inputProtocol ?? .mccs
        // A target with no Gigabyte value is dropped: sent as a Gigabyte value, it would pick another port.
        switchProtocol(of: key, from: old, to: .gigabyte, in: &next) { InputNames.translate($0, from: old, to: .gigabyte) }
    }

    /// Moves a display to another protocol within `next`, so one save: its inputs, preset targets and a pending retry
    /// (`target` translates a code; nil drops it).
    private func switchProtocol(of key: String, from old: InputProtocol, to proto: InputProtocol, in next: inout Config, target: (UInt16) -> UInt16?) {
        guard var d = next.displays[key] else { return }
        d.inputProtocol = proto; d.inputs = Self.inputs(from: d.inputs, was: old, now: proto); next.displays[key] = d
        for i in next.presets.indices { if let c = next.presets[i].targets[key] { next.presets[i].targets[key] = target(c) } }
        if let c = pendingRetry?.targets[key] { pendingRetry?.targets[key] = target(c) }
    }

    /// The user picked another switching method in Settings (standard or LG's; Gigabyte's is detected). Swaps the inputs,
    /// translates preset targets of the ports that map one to one (others keep their code), and scans again.
    func setInputProtocol(_ proto: InputProtocol, for key: String) {
        let old = inputProtocol(of: key)
        guard proto != old, proto != .gigabyte, old != .gigabyte, config.displays[key] != nil else { return }
        var next = config
        switchProtocol(of: key, from: old, to: proto, in: &next) { InputNames.translate($0, from: old, to: proto) ?? $0 }
        config = next; capabilityCodes[key] = nil; probing[key] = nil; refresh()
    }

    /// The new protocol's inputs. Standard and LG keep an existing label with the same code; otherwise a renamed port
    /// keeps its name, and an input is hidden when every input it translates from was.
    static func inputs(from old: [InputLabel], was oldProto: InputProtocol, now proto: InputProtocol) -> [InputLabel] {
        InputNames.defaults(for: proto).map { base in
            if proto != .gigabyte, let same = old.first(where: { $0.code == base.code }) { return same }
            var input = base
            let srcs = old.filter { InputNames.translate($0.code, from: oldProto, to: proto) == input.code }
            if let r = srcs.first(where: { $0.name != InputNames.name($0.code, protocol: oldProto) }) { input.name = r.name }
            if !srcs.isEmpty, srcs.allSatisfy(\.hidden) { input.hidden = true }
            return input
        }
    }

    private func seedDefaultPreset(from read: [String: DisplayStatus]) {
        isFirstLaunch = false; firstLaunchInputs = [:]; guard config.presets.isEmpty else { return }
        config.presets = [Preset(name: String(localized: "Back to Mac"), targets: read.compactMapValues(\.input),
            hotKey: HotKey(keyCode: UInt32(kVK_ANSI_M), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘M"))]
    }

    func displayName(_ key: String) -> String { config.displays[key]?.displayName ?? displays.first { $0.key == key }?.device.productName ?? key }
    func visibleInputs(for key: String) -> [InputLabel] { config.displays[key]?.inputs.filter { !$0.hidden } ?? [] }
    func inputProtocol(of key: String) -> InputProtocol { config.displays[key]?.inputProtocol ?? .mccs }
    func inputName(_ code: UInt16, for key: String) -> String { config.displays[key]?.inputs.first { $0.code == code }?.name ?? InputNames.name(code, protocol: inputProtocol(of: key)) }

    func addInput(_ code: UInt16, to key: String, name: String? = nil, hidden: Bool = false) {
        guard var d = config.displays[key], !d.inputs.contains(where: { $0.code == code }) else { return }
        d.inputs.append(InputLabel(code: code, name: name ?? InputNames.name(code, protocol: d.inputProtocol ?? .mccs), hidden: hidden))
        d.inputs.sort { $0.code < $1.code }; config.displays[key] = d
    }

    func setInput(_ code: UInt16, on key: String) { actionSerial += 1; switchInput(code, on: key, action: actionSerial) }

    private func switchInput(_ code: UInt16, on key: String, action: Int) {
        guard let i = displays.firstIndex(where: { $0.key == key }) else { return }
        let dev = displays[i].device, flight = dev.flightKey; displays[i].status = .input(code)
        let serial = (switches[flight]?.latest ?? 0) + 1; switches[flight] = (serial, (switches[flight]?.pending ?? 0) + 1)
        let finish = deliver { (s: AppState, r: (WriteResult, DDCReadResult?)) in s.finishSwitch(dev, code: code, serial: serial, action: action, sent: r.0, reply: r.1) }
        executor.io { [weak self, after = executor.ioAfter] in
            guard self != nil else { return }; let sent = dev.writeInput(code)
            guard sent == .sent else { finish((sent, nil)); return }
            after(1.5) { [weak self] in guard self != nil else { return }; finish((sent, dev.readInput())) }
        }
    }

    private func finishSwitch(_ device: any DisplayDevice, code: UInt16, serial: Int, action: Int, sent: WriteResult, reply: DDCReadResult?) {
        let flight = device.flightKey; guard let active = switches[flight] else { return }
        let current = active.latest == serial; switches[flight] = active.pending == 1 ? nil : (active.latest, active.pending - 1)
        guard let d = currentDisplay(device) else { return }
        let key = d.key, valid = d.device.inputProtocol == device.inputProtocol ? reply : nil
        if case .value(let actual, _) = valid { record(.input(actual), for: d, completing: current) }
        else if current, sent == .failed { record(d.confirmed ?? .failed, for: d, completing: true) }
        guard current else { return }
        let outcome = SwitchOutcome.evaluate(requested: code, sent: sent != .failed, readBack: valid)
        DDCDevice.log.notice("Switch \(device.port, privacy: .public) to \(code, privacy: .public): \(String(describing: outcome), privacy: .public)")
        // A method that can't report the input would end every switch unconfirmed and say so.
        if outcome == .unconfirmed, !device.inputProtocol.reportsInput { return }
        guard let msg = outcome.message(display: displayName(key), requested: inputName(code, for: key), actual: { self.inputName($0, for: key) }) else { return }
        if let shown = shownWarning, lastAction == shown.message, action < shown.action || (action == shown.action && outcome.severity < shown.severity) { return }
        flash(msg); shownWarning = (msg, outcome.severity, action)
    }

    func apply(_ preset: Preset) {
        pendingRetry = nil; actionSerial += 1; let action = actionSerial
        let (found, ambTargets, missing) = DisplayKeys.resolveAll(preset.targets, in: displays.map(\.entry))
        for (key, code) in found.sorted(by: { $0.key < $1.key }) { switchInput(code, on: key, action: action) }
        let amb = ambTargets.map(displayName)
        DDCDevice.log.notice("Applying preset \(preset.name): \(preset.targets.count, privacy: .public) targets, \(amb.count, privacy: .public) ambiguous, \(missing.count, privacy: .public) missing")
        let summary = flashSummary(preset.name, ambiguous: amb, missing: missing.keys); shownWarning = (summary, Int.min, action)
        if !missing.isEmpty {
            pendingRetry = (missing, Set(displays.filter { found[$0.key] != nil }.map { $0.device.flightKey }), preset.name, amb, summary, action)
            refresh()
        }
    }

    private func runPendingRetry() {
        guard let (missing, switched, name, amb, summary, action) = pendingRetry else { return }
        pendingRetry = nil
        let res = DisplayKeys.resolveAll(missing, in: displays.map(\.entry))
        let done = Set(displays.filter { switched.contains($0.device.flightKey) }.map(\.key))
        let found = res.found.filter { !done.contains($0.key) }
        if !found.isEmpty || !res.ambiguous.isEmpty, lastAction == nil || lastAction == summary {
            shownWarning = (flashSummary(name, ambiguous: amb + res.ambiguous.map(displayName), missing: res.missing.keys), Int.min, action)
        }
        for (key, code) in found.sorted(by: { $0.key < $1.key }) { switchInput(code, on: key, action: action) }
    }

    @discardableResult
    private func flashSummary(_ preset: String, ambiguous: [String], missing: some Collection<String>) -> String {
        var notes: [String] = []
        if !ambiguous.isEmpty { notes.append(String(localized: "two identical displays, assign this preset again: \(ambiguous.joined(separator: ", "))")) }
        if !missing.isEmpty { notes.append(String(localized: "not found: \(missing.sorted().map(displayName).joined(separator: ", "))")) }
        let msg = notes.isEmpty ? String(localized: "Applied “\(preset)”") : String(localized: "Applied “\(preset)” (\(notes.joined(separator: "; ")))")
        flash(msg); return msg
    }

    func readCurrentInput(of key: String, completion: @escaping (DisplayStatus, _ key: String) -> Void) {
        guard let dev = displays.first(where: { $0.key == key })?.device else { completion(.failed, key); return }
        runIO({ DisplayStatus(dev.readInput()) }) { state, status in
            guard let now = state.currentDisplay(dev) else { completion(.failed, key); return }
            guard now.device.inputProtocol == dev.inputProtocol else { completion(.failed, now.key); return }
            state.record(status, for: now); completion(status, now.key)
        }
    }

    private func flash(_ message: String) { lastAction = message; clearMessage = delayed(replacing: clearMessage, after: flashDuration) { $0.lastAction = nil } }
    func dismissLegacyLoginNotice() { LegacyNotice.dismiss(defaults: defaults); showsLegacyLoginNotice = false }

    private func registerHotKeys() {
        var problems: [UUID: HotKeyProblem] = [:], seen: Set<HotKey.Combo> = [], bindings: [(HotKey, () -> Void)] = [], owners: [UUID] = []
        for preset in hotKeysPaused ? [] : config.presets {
            guard let hk = preset.hotKey else { continue }
            guard seen.insert(hk.combo).inserted else { problems[preset.id] = .duplicate; continue }
            let id = preset.id
            bindings.append((hk, { [weak self] in Task { @MainActor in if let c = self?.config.presets.first(where: { $0.id == id }) { self?.apply(c) } } }))
            owners.append(id)
        }
        for i in hotKeys.register(bindings) where owners.indices.contains(i) { problems[owners[i]] = .unavailable }
        hotKeyProblems = problems
    }
}
