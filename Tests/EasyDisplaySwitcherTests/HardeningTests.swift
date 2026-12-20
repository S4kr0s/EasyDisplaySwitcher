import AppKit
import Carbon.HIToolbox
import SwiftUI
import Testing
@testable import EasyDisplaySwitcher

@MainActor @Suite struct StateHardeningTests {
    private var deferred: DisplayExecutor {
        var executor = DisplayExecutor.immediate
        executor.debounce = 0.05
        return executor
    }

    @Test func staleSettingsBindingsSurviveRemovalAndReordering() throws {
        let sandbox = Sandbox()
        let state = makeState(FakeSource([FakeDevice("A", port: "dispext0")]), sandbox: sandbox, executor: deferred)
        let display = state.displayBinding("A")
        let name = display.customName
        let first = try #require(display.wrappedValue.inputs.first)
        let row = display.inputs.row(first)
        display.wrappedValue.inputs.reverse()
        row.name.wrappedValue = "Desk"
        #expect(display.wrappedValue.inputs.last?.name == "Desk")
        display.wrappedValue.inputs.removeAll { $0.id == first.id }
        let remaining = display.wrappedValue.inputs
        row.name.wrappedValue = "stale"
        #expect(display.wrappedValue.inputs == remaining)
        state.config.displays["A"] = nil
        for _ in 0..<1_000 {
            name.wrappedValue = "removed"
            row.hidden.wrappedValue.toggle()
            #expect(display.wrappedValue.productName == "A")
            #expect(row.wrappedValue == first)
        }
        #expect(state.config.displays.isEmpty)
    }

    @Test func aRemovedPresetsRecorderCannotChangeItsReplacement() throws {
        var presets = [Preset(name: "old")]
        let binding = Binding(get: { presets }, set: { presets = $0 })
        let row = binding.row(try #require(presets.first))
        let replacement = Preset(name: "new")
        presets = [replacement]
        row.hotKey.wrappedValue = HotKey(keyCode: 0, carbonModifiers: 1, label: "stale")
        #expect(presets == [replacement])
    }

    @Test func editBurstCoalescesAndFlushIsIdempotent() async throws {
        let sandbox = Sandbox()
        let hotKeys = FakeHotKeys()
        let device = FakeDevice("A", port: "dispext0")
        device.caps = "vcp(60(01 02 20 21 21 22))"
        let source = FakeSource([device])
        let state = makeState(source, sandbox: sandbox, hotKeys: hotKeys, executor: deferred)
        let calls = hotKeys.calls
        #expect(state.config.displays["A"]?.inputs.filter { $0.code == 0x21 }.count == 1)
        for i in 0..<1_000 {
            state.config.displays["A"]?.customName = "Desk \(i)"
            state.config.presets[0].name = "Preset \(i)"
            state.config.presets[0].targets["A"] = UInt16(i)
            state.config.presets[0].hotKey?.label = "Label \(i)"
        }
        #expect(!sandbox.store.exists)
        #expect(hotKeys.calls == calls)
        #expect(source.scans == 1)
        for _ in 0..<100 where !sandbox.store.exists { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try sandbox.store.load() == state.config)
        func inode() throws -> NSNumber? {
            try FileManager.default.attributesOfItem(atPath: sandbox.store.fileURL.path)[.systemFileNumber] as? NSNumber
        }
        let original = try #require(try inode())
        state.config.presets[0].name = "temporary"
        state.config.presets[0].name = "Preset 999"
        state.flushConfig()
        #expect(try inode() == original)
        state.config.presets[0].hotKey?.keyCode = 1
        #expect(hotKeys.calls == calls + 1)
        state.config.presets[0].id = UUID()
        #expect(hotKeys.calls == calls + 2)
        state.flushConfig()
        #expect(try sandbox.store.load() == state.config)
        let final = try #require(try inode())
        state.flushConfig()
        try await Task.sleep(for: .milliseconds(120))
        #expect(try inode() == final)
    }

    @Test func failedWriteIsRetriedAndFlushWaitsForEarlierWrites() {
        var writes: [Config] = []
        let writer = ConfigWriter(saved: Config()) { config in
            writes.append(config)
            return writes.count > 1
        }
        let a = Config(presets: [Preset(name: "A")]), b = Config(presets: [Preset(name: "B")])
        writer.write(a, flush: false)
        writer.write(a, flush: false)
        writer.write(a, flush: false)
        writer.write(b, flush: true)
        writer.write(b, flush: true)
        #expect(writes == [a, a, b])
    }

    @Test func notificationStormTriggersOneRefreshAndNoPolling() async throws {
        let sandbox = Sandbox()
        let source = FakeSource([])
        let center = NotificationCenter()
        let state = makeState(source, sandbox: sandbox, center: center, workspace: center, executor: deferred)
        source.devices = [FakeDevice("desk", port: "dispext0")]
        for _ in 0..<100 {
            center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        }
        for _ in 0..<100 where source.scans == 1 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(120))
        #expect(source.scans == 2)
        #expect(state.displays.map(\.key) == ["desk"])
        state.refresh()
        #expect(source.scans == 3)
    }

    @Test func pendingIOAndNotificationObserversDoNotKeepStateAlive() {
        let sandbox = Sandbox(), held = HeldWork()
        let center = NotificationCenter()
        let device = FakeDevice("A", port: "dispext0")
        var state: AppState? = makeState(FakeSource([device]), sandbox: sandbox, center: center, executor: held.executor)
        let owner = { [weak state] in state }
        #expect(device.reads == 0)
        held.runIO(); held.runMain()
        held.runIO(); held.runMain()
        state?.setInput(0x11, on: "A")
        held.runIO()
        state = nil
        #expect(owner() == nil)
        held.runIO(); held.runMain()
        #expect(device.reads == 1)
    }

    @Test func corruptConfigIsPreservedBeforeFirstRunRecovery() throws {
        let sandbox = Sandbox()
        try FileManager.default.createDirectory(at: sandbox.folder, withIntermediateDirectories: true)
        let bad = Data(#"{"presets":[{"name":"broken"}],"displays":{}}"#.utf8)
        try bad.write(to: sandbox.store.fileURL)
        let state = makeState(FakeSource([]), sandbox: sandbox)
        #expect(state.config.presets.first?.name == "Back to Mac")
        let files = try FileManager.default.contentsOfDirectory(at: sandbox.folder, includingPropertiesForKeys: nil)
        let backup = try #require(files.first { $0.lastPathComponent.hasPrefix("config.json.invalid-") })
        #expect(try Data(contentsOf: backup) == bad)
        #expect(try sandbox.store.load() == state.config)
    }

    @Test func duplicateRowIDsAndMismatchedKeysAreRepaired() throws {
        let sandbox = Sandbox()
        let preset = Preset(name: "P")
        let input = InputLabel(code: 1, name: "VGA")
        let display = DisplayConfig(key: "wrong", productName: "Monitor", inputs: [input, input])
        sandbox.store.save(Config(displays: ["A": display], presets: [preset, preset]))
        let config = try #require(try sandbox.store.load())
        #expect(Set(config.presets.map(\.id)).count == 2)
        #expect(config.displays["A"]?.key == "A")
        #expect(config.displays["A"]?.inputs == [input])
    }

    @Test func lateCapabilitiesCannotContaminateAReplacementMonitor() {
        let sandbox = Sandbox(), held = HeldWork()
        let old = FakeDevice("A", port: "dispext0"), new = FakeDevice("A", port: "dispext1")
        old.caps = "vcp(60(20))"
        new.caps = "vcp(60(21))"
        let source = FakeSource([old])
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain()
        source.devices = [new]
        state.refresh()
        held.runIO(); held.runMain(reversed: true)
        held.runIO(); held.runMain()
        let codes = state.visibleInputs(for: "A").map(\.code)
        #expect(codes.contains(0x21))
        #expect(!codes.contains(0x20))
    }

    @Test func carbonIgnoresMalformedForeignAndRetiredEvents() throws {
        let center = HotKeyCenter()
        let target = try #require(GetApplicationEventTarget())
        let key = HotKey(keyCode: UInt32(kVK_F16), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘F16")
        var fired = 0
        center.register([(key, { fired += 1 })])
        let first = try #require(center.registeredID)
        center.register([(key, { fired += 1 })])
        defer { center.register([]) }
        let current = try #require(center.registeredID)
        var raw: EventRef?
        try #require(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &raw) == noErr)
        let event = try #require(raw)
        defer { ReleaseEvent(event) }
        SendEventToEventTarget(event, target)
        func send(_ id: UInt32, signature: OSType = HotKeyCenter.signature) {
            var value = EventHotKeyID(signature: signature, id: id)
            let result = SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           MemoryLayout<EventHotKeyID>.size, &value)
            #expect(result == noErr)
            SendEventToEventTarget(event, target)
        }
        send(first)
        send(current, signature: 0)
        #expect(fired == 0)
        send(current)
        #expect(fired == 1)
    }

    @Test func invalidRegistrationIndicesAreIgnored() {
        final class InvalidRegistry: HotKeyRegistering {
            func register(_ bindings: [(HotKey, () -> Void)]) -> Set<Int> { [-1, 0, .max] }
        }
        let sandbox = Sandbox()
        let state = AppState(source: FakeSource([]), store: sandbox.store, hotKeys: InvalidRegistry(),
                             executor: .immediate, defaults: sandbox.defaults, oldAppInstalled: false)
        #expect(state.hotKeyProblems == [state.config.presets[0].id: .unavailable])
    }
}

@Suite struct DDCFrameTests {
    private func read(_ bytes: [UInt8], attempts: Int = 1) -> DDCReadResult {
        DDCDevice.readVCP(0x60, subCode: nil, attempts: attempts, send: { _ in .sent },
                          receive: { _ in .reply(bytes) }, pause: { _ in }).0
    }

    @Test func truncatedVCPAndShortNullFrames() {
        var frame: [UInt8] = [0x6E, 0x88, 2, 0, 0x60, 0, 0, 0x1B, 0, 0x11]
        frame.append(frame.reduce(0x50, ^))
        for end in frame.indices {
            guard case .failed = read(Array(frame.prefix(end))) else { Issue.record("Accepted prefix \(end)"); return }
        }
        guard case .value(0x11, 0x1B) = read(frame) else { Issue.record("Rejected valid VCP frame"); return }
        guard case .failed = read(frame, attempts: -1) else { Issue.record("Unexpected retry"); return }
        guard case .refused = read([0x6E, 0x80, 0xBE]) else { Issue.record("Rejected null frame"); return }
        frame[10] ^= 1
        guard case .failed = read(frame) else { Issue.record("Accepted invalid checksum"); return }
    }

    @Test func malformedCapabilityLengthsNeverReadPastReply() {
        for length in UInt8.min...UInt8.max {
            for size in 0...38 {
                var reply: [UInt8] = [0x6E, length, 0xE3, 0, 0]
                reply += Array(repeating: 0, count: 33)
                let bytes = Array(reply.prefix(size))
                let result = DDCDevice.readCapabilities(send: { _ in .sent }, receive: { _ in .reply(bytes) }, pause: { _ in })
                #expect(result == nil)
            }
        }
    }

    @Test func concurrentReadsRespectPortTimeout() {
        let device = DDCDevice(key: "A", productName: "Desk", port: "dispext0", vendor: "DEL", service: NSObject())
        var sends = 0
        device.testTransport = ({ _, _ in sends += 1; return .timedOut }, { _, _ in .failed })
        DispatchQueue.concurrentPerform(iterations: 500) { i in
            if i.isMultiple(of: 2) { _ = device.readInput() } else { _ = device.capabilities() }
        }
        #expect(sends == 1)
        #expect(device.writeInput(0x11) == .failed)
        #expect(sends == 2)
    }
}
