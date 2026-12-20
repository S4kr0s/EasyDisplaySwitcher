import Foundation
@testable import EasyDisplaySwitcher

final class FakeDevice: DisplayDevice, @unchecked Sendable {
    let baseKey: String
    let productName: String
    let port: String
    /// The protocol the scan detected; `inputProtocol` is that or the user's pick (see `FakeSource.scan`).
    let detectedProtocol: InputProtocol
    private(set) var inputProtocol: InputProtocol
    /// The input the monitor is on; nil means it doesn't answer reads.
    var current: UInt16?
    var refusesReads = false
    var writeSucceeds = true
    /// Accepts the write but stays on its input (unused input code, no signal).
    var ignoresWrites = false
    var caps: String?
    private(set) var writes: [UInt16] = []

    init(_ baseKey: String, port: String, name: String = "Monitor", protocol proto: InputProtocol = .mccs,
         current: UInt16? = 0x0F) {
        self.baseKey = baseKey
        self.port = port
        productName = name
        inputProtocol = proto
        detectedProtocol = proto
        self.current = current
    }

    /// What `DDCDevice.apply(chosen:)` does for a real monitor.
    func apply(chosen: [String: InputProtocol]) {
        inputProtocol = InputProtocol.resolved(detected: detectedProtocol, baseKey: baseKey, port: port, chosen: chosen)
    }

    private(set) var reads = 0

    func readInput() -> DDCReadResult {
        reads += 1
        if refusesReads { return .refused }
        guard let current else { return .failed }
        return .value(current: current, max: 0x1B)
    }

    /// The next this many writes fail, then writes behave as `writeSucceeds` says.
    var failingWrites = 0
    /// Stops answering reads after a write (the monitor switched away from this Mac).
    var goesSilentAfterWrite = false
    /// Codes whose write fails (the rest behave as `writeSucceeds` says).
    var failingCodes: Set<UInt16> = []
    /// The repeat of a write times out: the port stopped answering mid-switch.
    var repeatTimesOut = false

    func writeInput(_ code: UInt16) -> WriteResult {
        writes.append(code)
        if failingWrites > 0 { failingWrites -= 1; return .failed }
        if failingCodes.contains(code) { return .failed }
        guard writeSucceeds else { return .failed }
        if !ignoresWrites, current != nil { current = code }
        if goesSilentAfterWrite || repeatTimesOut { current = nil }
        return repeatTimesOut ? .sentThenSilent : .sent
    }

    func capabilities() -> String? { caps }
}

final class FakeSource: DisplaySource, @unchecked Sendable {
    var devices: [FakeDevice]
    var inventory: DisplayInventory?
    private(set) var scans = 0
    /// The picks the last scan got.
    private(set) var lastChosen: [String: InputProtocol] = [:]

    init(_ devices: [FakeDevice]) { self.devices = devices }

    func scan(chosen: [String: InputProtocol]) -> DisplayScan {
        scans += 1
        lastChosen = chosen
        devices.forEach { $0.apply(chosen: chosen) }
        return DisplayScan(devices: devices,
                           inventory: inventory ?? DisplayInventory(ddcCount: devices.count, externalCount: devices.count))
    }
}

final class FakeHotKeys: HotKeyRegistering {
    /// Key codes the "system" refuses.
    var taken: Set<UInt32> = []
    private(set) var registered: [HotKey] = []
    private(set) var calls = 0

    func register(_ bindings: [(HotKey, () -> Void)]) -> Set<Int> {
        calls += 1
        registered = bindings.map(\.0)
        return Set(bindings.indices.filter { taken.contains(bindings[$0].0.keyCode) })
    }
}

/// Runs io work only when `drain()` is called (in order, like the serial io queue); main work runs at once.
final class QueuedIO: @unchecked Sendable {
    private var pending: [() -> Void] = []
    var executor: DisplayExecutor {
        DisplayExecutor(io: { self.pending.append($0) }, ioAfter: { _, work in self.pending.append(work) }, main: { $0() })
    }
    func drain() { while !pending.isEmpty { pending.removeFirst()() } }
}

/// Holds both io and main work until the test runs it, so a test can force an order the serial queues allow
/// only in theory (a newer scan's result landing before an older read's).
final class HeldWork: @unchecked Sendable {
    private(set) var io: [() -> Void] = []
    private(set) var main: [() -> Void] = []
    var executor: DisplayExecutor {
        DisplayExecutor(io: { self.io.append($0) }, ioAfter: { _, work in self.io.append(work) }, main: { self.main.append($0) })
    }
    func runIO() { let work = io; io = []; work.forEach { $0() } }
    /// Runs only the io work queued at `index`.
    func runIO(at index: Int) { io.remove(at: index)() }
    func runMain(reversed: Bool = false) { let work = main; main = []; (reversed ? work.reversed() : work).forEach { $0() } }
    /// Runs only the main work queued at `index`, as if the others were delivered later.
    func runMain(at index: Int) { main.remove(at: index)() }
}

extension DisplayExecutor {
    static let immediate = DisplayExecutor(io: { $0() }, ioAfter: { _, work in work() }, main: { $0() }, debounce: 0)
}

/// A config folder and a defaults domain that disappear after the test.
final class Sandbox {
    let folder: URL
    let suite: String
    let defaults: UserDefaults

    init() {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("EDS Tests \(UUID().uuidString)", isDirectory: true)
        suite = "de.sakros.EasyDisplaySwitcher.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    var store: ConfigStore { ConfigStore(directoryURL: folder) }

    deinit {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
func makeState(_ source: FakeSource, sandbox: Sandbox, hotKeys: FakeHotKeys = FakeHotKeys(),
               center: NotificationCenter = NotificationCenter(), workspace: NotificationCenter = NotificationCenter(),
               oldAppInstalled: Bool = false, executor: DisplayExecutor = .immediate) -> AppState {
    AppState(source: source, store: sandbox.store, hotKeys: hotKeys, executor: executor, defaults: sandbox.defaults,
             notificationCenter: center, workspaceCenter: workspace, oldAppInstalled: oldAppInstalled)
}
