import AppKit
import EasyKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import EasyDisplaySwitcher

@MainActor @Suite struct AppStateTests {
    @Test func firstLaunchSeedsBackToMac() {
        let sandbox = Sandbox()
        let a = FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 2)
        let b = FakeDevice("PHL-2-2", port: "dispext1", current: 0x11)
        let hotKeys = FakeHotKeys()
        let state = makeState(FakeSource([a, b]), sandbox: sandbox, hotKeys: hotKeys)
        #expect(state.config.presets.count == 1)
        let preset = state.config.presets[0]
        #expect(preset.targets == ["GBT-1-1": 2, "PHL-2-2": 0x11])
        #expect(preset.hotKey?.label == "⌃⌥⌘M")
        #expect(hotKeys.registered.map(\.label) == ["⌃⌥⌘M"])
        #expect(sandbox.store.exists)
    }

    @Test func laterLaunchDoesNotSeed() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let state = makeState(FakeSource([FakeDevice("A-1-1", port: "dispext0")]), sandbox: sandbox)
        #expect(state.config.presets.isEmpty)
    }

    @Test func twoIdenticalDisplaysDoNotCrashAndGetOwnKeys() {
        let sandbox = Sandbox()
        let source = FakeSource([FakeDevice("DEL-1-?", port: "dispext0"), FakeDevice("DEL-1-?", port: "dispext1")])
        let state = makeState(source, sandbox: sandbox)
        #expect(state.displays.map(\.key) == ["DEL-1-?@dispext0", "DEL-1-?@dispext1"])
        #expect(state.config.displays["DEL-1-?@dispext1"]?.productName == "Monitor (dispext1)")
        state.refresh()
        #expect(state.displays.count == 2)
    }

    @Test func ambiguousTargetWritesNothingInEitherPass() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let first = FakeDevice("DEL-1-?", port: "dispext0")
        let second = FakeDevice("DEL-1-?", port: "dispext1")
        let source = FakeSource([first, second])
        let state = makeState(source, sandbox: sandbox)
        // Saved while only one of the two was connected.
        state.apply(Preset(name: "Old", targets: ["DEL-1-?": 0x11, "GONE-9-9": 0x12]))
        #expect(first.writes.isEmpty)
        #expect(second.writes.isEmpty)
        #expect(state.lastAction?.contains("two identical displays") == true)
        #expect(state.lastAction?.contains("not found") == true)
    }

    @Test func qualifiedTargetsSwitchTheRightTwin() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let first = FakeDevice("DEL-1-?", port: "dispext0")
        let second = FakeDevice("DEL-1-?", port: "dispext1")
        let state = makeState(FakeSource([second, first]), sandbox: sandbox)
        state.apply(Preset(name: "Work", targets: ["DEL-1-?@dispext1": 0x11]))
        #expect(first.writes.isEmpty)
        #expect(second.writes == [0x11])
        #expect(state.lastAction == "Applied “Work”")
    }

    @Test func missingTargetIsRetriedAfterRescan() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        let late = FakeDevice("A-1-1", port: "dispext0")
        source.devices = [late]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x12]))
        #expect(late.writes == [0x12])
        #expect(state.displays.map(\.key) == ["A-1-1"])
    }

    @Test func twoTargetsForOneSurvivingTwinSendOneCommand() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let first = FakeDevice("DEL-1-?", port: "dispext0")
        let second = FakeDevice("DEL-1-?", port: "dispext1")
        let source = FakeSource([first, second])
        let state = makeState(source, sandbox: sandbox)
        // A legacy plain target plus a port-qualified one; then the other twin is unplugged.
        let preset = Preset(name: "Work", targets: ["DEL-1-?": 0x11, "DEL-1-?@dispext1": 0x12])
        source.devices = [second]
        state.refresh()
        state.apply(preset)
        #expect(first.writes.isEmpty)
        #expect(second.writes == [0x12])
    }

    @Test func retriedTwinThatReplacedASwitchedOneIsSwitched() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let first = FakeDevice("DEL-1-?", port: "dispext0")
        let second = FakeDevice("DEL-1-?", port: "dispext1")
        let source = FakeSource([first])
        let state = makeState(source, sandbox: sandbox)
        // dispext0 is switched by the plain target; before the retry scan dispext1 replaces it under the same key.
        source.devices = [second]
        state.apply(Preset(name: "Work", targets: ["DEL-1-?": 0x11, "DEL-1-?@dispext1": 0x12]))
        #expect(first.writes == [0x11])
        #expect(second.writes == [0x12])
    }

    @Test func retriedTargetReportsAFailedSend() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        let late = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        late.writeSucceeds = false
        source.devices = [late]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x12]))
        #expect(late.writes == [0x12])
        #expect(state.lastAction?.hasPrefix("Couldn’t send the switch command") == true)
    }

    @Test func retriedTargetIsReadBack() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        let late = FakeDevice("A-1-1", port: "dispext0", name: "Desk", current: 0x0F)
        late.ignoresWrites = true
        source.devices = [late]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11]))
        #expect(state.lastAction == "Desk didn’t switch to HDMI 1 (still on DisplayPort 1).")
    }

    @Test func failedWriteRevertsStatusAndSaysSo() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        device.writeSucceeds = false
        let state = makeState(FakeSource([device]), sandbox: sandbox)
        state.setInput(0x11, on: "A-1-1")
        #expect(state.displays[0].status == .input(0x0F))
        #expect(state.lastAction?.hasPrefix("Couldn’t send the switch command") == true)
    }

    @Test func overlappingFailedWritesKeepTheRealInput() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let queue = QueuedIO()
        let state = makeState(FakeSource([device]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        #expect(state.displays[0].status == .input(0x0F))
        device.writeSucceeds = false
        state.setInput(0x11, on: "A-1-1")
        state.setInput(0x12, on: "A-1-1")
        let readsBefore = device.reads
        queue.drain()
        #expect(device.writes == [0x11, 0x12])
        #expect(state.displays[0].status == .input(0x0F))
        // A failed write may have been a 6 s I2C timeout: no second request to the same port after it.
        #expect(device.reads == readsBefore)
    }

    @Test func anOlderFailedWriteLeavesANewerSwitchAlone() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        // Doesn't answer reads, as many monitors do right after switching away from this Mac.
        let device = FakeDevice("A-1-1", port: "dispext0", current: nil)
        let queue = QueuedIO()
        let state = makeState(FakeSource([device]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        device.failingWrites = 1
        state.setInput(0x11, on: "A-1-1")
        state.setInput(0x12, on: "A-1-1")
        queue.drain()
        #expect(device.writes == [0x11, 0x12])
        #expect(state.displays[0].status == .input(0x12))
    }

    @Test func theRetryScansReadDoesNotUndoTheRetriedSwitch() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        let late = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        late.goesSilentAfterWrite = true // switched away from this Mac: no more replies
        source.devices = [late]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11]))
        queue.drain()
        #expect(late.writes == [0x11])
        #expect(state.displays[0].status == .input(0x11))
    }

    @Test func anOlderReadBackDoesNotReportANewerSwitchAsFailed() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", name: "Desk", current: 0x0F)
        let queue = QueuedIO()
        let state = makeState(FakeSource([device]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1")
        state.setInput(0x12, on: "A-1-1")
        queue.drain()
        #expect(state.displays[0].status == .input(0x12))
        #expect(state.lastAction?.contains("didn’t switch") != true)
    }

    @Test func aNewerFailedSwitchFallsBackToWhatTheOlderOneReached() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        device.failingCodes = [0x12]
        let queue = QueuedIO()
        let state = makeState(FakeSource([device]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1") // reaches the monitor
        state.setInput(0x12, on: "A-1-1") // fails before the first one is read back
        queue.drain()
        #expect(device.current == 0x11)
        #expect(state.displays[0].status == .input(0x11))
    }

    @Test func aTwinThatReplacesASwitchingMonitorShowsItsOwnInput() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let first = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        first.goesSilentAfterWrite = true // unplugged right after the write: the read-back fails
        let source = FakeSource([first])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        let second = FakeDevice("A-1-1", port: "dispext1", current: 0x0F)
        source.devices = [second] // same model on another port: same key
        state.refresh()
        state.setInput(0x11, on: "A-1-1") // still the first monitor's handle
        queue.drain()
        #expect(first.writes == [0x11])
        #expect(state.displays.map(\.device.port) == ["dispext1"])
        #expect(state.displays[0].status == .input(0x0F))
    }

    @Test func aDifferentModelOnASwitchedPortIsRetried() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let a = FakeDevice("A-1-1", port: "dispext0")
        let b = FakeDevice("B-2-2", port: "dispext0")
        let source = FakeSource([a])
        let state = makeState(source, sandbox: sandbox)
        source.devices = [b] // swapped on the same port before the retry scan
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11, "B-2-2": 0x12]))
        #expect(a.writes == [0x11])
        #expect(b.writes == [0x12])
    }

    @Test func readCurrentInputOfAReplacedMonitorIsNotUsed() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let first = FakeDevice("A-1-1", port: "dispext0", current: 0x11)
        let source = FakeSource([first])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        source.devices = [FakeDevice("A-1-1", port: "dispext1", current: 0x0F)] // same key, another port
        state.refresh()
        var read: DisplayStatus?
        state.readCurrentInput(of: "A-1-1") { status, _ in read = status } // still the first monitor's handle
        queue.drain()
        #expect(read == .failed)
        #expect(state.displays[0].status == .input(0x0F))
    }

    @Test func aSuccessfulRetryClearsNotFound() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        source.devices = [FakeDevice("A-1-1", port: "dispext0", current: 0x0F)]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11, "B-2-2": 0x12]))
        #expect(state.lastAction == "Applied “P” (not found: B-2-2)")
    }

    @Test func anOlderReadIsNotAppliedToATwinOnAnotherPort() {
        let sandbox = Sandbox() // first launch: the reads seed Back to Mac
        let first = FakeDevice("A-1-1", port: "dispext0", current: 0x11)
        let source = FakeSource([first])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the first scan is applied and its read queued
        source.devices = [FakeDevice("A-1-1", port: "dispext1", current: 0x0F)]
        state.refresh()
        held.runIO() // the first monitor's read and the second scan
        held.runMain(reversed: true) // the second scan lands first, then the first monitor's reply
        #expect(state.displays[0].status == .reading) // not 0x11, which the first-launch preset would save
        #expect(state.config.presets.isEmpty) // nor is Back to Mac saved before the second monitor answers
        held.runIO(); held.runMain() // the second monitor's own read
        #expect(state.displays.map(\.device.port) == ["dispext1"])
        #expect(state.displays[0].status == .input(0x0F))
        #expect(state.config.presets.first?.targets == ["A-1-1": 0x0F])
        held.runIO(); held.runMain()
    }

    @Test func aRetryThatFindsTwinsStillSaysSo() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        let unique = FakeDevice("B-2-2", port: "dispext2")
        source.devices = [FakeDevice("A-1-1", port: "dispext0"), FakeDevice("A-1-1", port: "dispext1"), unique]
        state.apply(Preset(name: "Work", targets: ["A-1-1": 0x11, "B-2-2": 0x12]))
        #expect(unique.writes == [0x12])
        #expect(state.lastAction?.contains("two identical displays") == true)
    }

    @Test func readCurrentInputDoesNotUndoASwitchInFlight() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([device])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        var read: DisplayStatus?
        state.readCurrentInput(of: "A-1-1") { status, _ in read = status }
        device.goesSilentAfterWrite = true // the read-back after the switch gets no reply
        state.setInput(0x11, on: "A-1-1")
        queue.drain()
        #expect(read == .input(0x0F)) // Settings still gets the code it read
        #expect(state.displays.first?.status == .input(0x11))
    }

    @Test func aPortThatWentSilentDuringTheSwitchIsNotReadBack() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([device])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        let readsBefore = device.reads
        device.repeatTimesOut = true
        state.setInput(0x11, on: "A-1-1")
        queue.drain()
        #expect(device.reads == readsBefore) // no second multi-second timeout on the shared queue
        #expect(state.displays.first?.status == .input(0x11))
        #expect(state.lastAction?.contains("can’t be confirmed") == true)
    }

    @Test func theRetryKeepsAnEarlierSwitchFailure() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let here = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        here.failingCodes = [0x11]
        let source = FakeSource([here])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        let back = FakeDevice("B-2-2", port: "dispext1", current: 0x0F)
        source.devices = [here, back]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11, "B-2-2": 0x12]))
        queue.drain()
        #expect(back.writes == [0x12])
        #expect(state.lastAction?.contains("Couldn’t send") == true)
    }

    @Test func aReplacedMonitorDoesNotGetTheOldOnesWarning() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let old = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        old.goesSilentAfterWrite = true // its read-back fails: "can't be confirmed"
        let source = FakeSource([old])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1")
        source.devices = [FakeDevice("A-1-1", port: "dispext1", current: 0x0F)]
        state.refresh()
        queue.drain()
        #expect(state.lastAction == nil)
    }

    @Test func backToMacIsSeededFromTheReadNotARequestedInput() {
        let sandbox = Sandbox()
        let mac = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        mac.writeSucceeds = false
        let held = HeldWork()
        let state = makeState(FakeSource([mac]), sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the first scan is applied and its read queued
        state.setInput(0x11, on: "A-1-1") // picked before the first read is back
        held.runIO(); held.runMain() // the read (0x0F), then the failed write
        #expect(state.displays[0].status == .input(0x0F))
        #expect(state.config.presets.first?.targets == ["A-1-1": 0x0F])
    }

    @Test func aTwinThatStaysGetsItsWarningWhenTheOtherIsUnplugged() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let stays = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        stays.ignoresWrites = true
        let source = FakeSource([stays, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1@dispext0")
        source.devices = [stays] // its twin is unplugged before the read-back
        state.refresh()
        queue.drain()
        #expect(state.displays.map(\.key) == ["A-1-1@dispext0"])
        #expect(state.lastAction != nil)
        #expect(state.lastAction?.contains(state.inputName(0x0F, for: "A-1-1@dispext0")) == true)
    }

    @Test func aTwinKeepsItsEditedInputsWhenTheOtherIsUnplugged() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let stays = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([stays, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)])
        let state = makeState(source, sandbox: sandbox)
        let key = "A-1-1@dispext0"
        let index = state.config.displays[key]!.inputs.firstIndex { $0.code == 0x0F }!
        state.config.displays[key]!.inputs[index].name = "Work PC"
        source.devices = [stays]
        state.refresh()
        #expect(state.displays.map(\.key) == [key])
        #expect(state.inputName(0x0F, for: state.displays[0].key) == "Work PC")
        state.apply(Preset(name: "Old", targets: ["A-1-1": 0x11])) // saved while it was alone before
        #expect(stays.writes == [0x11])
    }

    @Test func aReplacementsFailedSwitchDoesNotFallBackToTheOldMonitorsInput() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([FakeDevice("A-1-1", port: "dispext0", current: 0x0F)])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain() // scan, then the first monitor reads 0x0F
        let replacement = FakeDevice("A-1-1", port: "dispext1", current: 0x12)
        replacement.writeSucceeds = false
        source.devices = [replacement]
        state.refresh()
        held.runIO(); held.runMain() // the replacement takes the key; its read is queued
        state.setInput(0x11, on: "A-1-1")
        held.runIO() // its read, then the failed write
        held.runMain(at: 1) // the failure lands before the read
        #expect(state.displays[0].status != .input(0x0F)) // never the old monitor's input
        held.runMain()
        #expect(state.displays[0].status == .input(0x12))
    }

    @Test func anEmptyScansStaleReadDoesNotSeedAnEmptyBackToMac() {
        let sandbox = Sandbox()
        let source = FakeSource([])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the empty scan; its (empty) read is queued
        source.devices = [FakeDevice("A-1-1", port: "dispext0", current: 0x0F)]
        state.refresh()
        held.runIO() // the empty read and the second scan
        held.runMain(reversed: true) // the second scan lands first, then the empty read
        #expect(state.config.presets.isEmpty)
        held.runIO(); held.runMain()
        #expect(state.config.presets.first?.targets == ["A-1-1": 0x0F])
    }

    @Test func identicalGigabyteUnitsDoNotInheritAnMCCSConfig() {
        let sandbox = Sandbox()
        var saved = Config()
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: InputNames.defaults(for: .mccs),
                                                  inputProtocol: .mccs)
        sandbox.store.save(saved)
        let state = makeState(FakeSource([FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 0),
                                          FakeDevice("GBT-1-1", port: "dispext1", protocol: .gigabyte, current: 0)]),
                              sandbox: sandbox)
        for key in ["GBT-1-1@dispext0", "GBT-1-1@dispext1"] {
            #expect(state.config.displays[key]?.inputProtocol == .gigabyte)
            #expect(state.config.displays[key]?.inputs.map(\.code) == InputNames.defaults(for: .gigabyte).map(\.code))
        }
    }

    @Test func aSwitchIsConfirmedWhenATwinArrivesBeforeItsReadBack() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let lone = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([lone])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain()
        lone.ignoresWrites = true // still switching when the refresh reads it
        state.setInput(0x11, on: "A-1-1")
        source.devices = [lone, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)]
        state.refresh()
        held.runIO() // the write (its read-back queued) and the scan
        held.runMain() // the twin arrives: both get port keys, their reads are queued after the read-back
        held.runIO(at: held.io.count - 1) // the refresh reads the old input (queued after capability probes)
        lone.current = 0x11 // the switch completes
        held.runIO() // the read-back and the twin's read
        held.runMain()
        #expect(state.displays.first { $0.device.port == "dispext0" }?.status == .input(0x11))
    }

    @Test func aScanUnderATwinsNewKeyDoesNotUndoAnUnconfirmedSwitch() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let lone = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([lone])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain()
        lone.ignoresWrites = true // still switching when the refresh reads it
        state.setInput(0x11, on: "A-1-1")
        source.devices = [lone, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)]
        state.refresh()
        held.runIO() // the write (its read-back queued) and the scan
        held.runMain() // the twin arrives: the switched monitor's key becomes "A-1-1@dispext0"
        held.runIO(at: held.io.count - 1) // the refresh reads the old input, while the switch is under way
        held.runMain()
        lone.current = nil // the read-back gets no answer: the switch stays unconfirmed
        held.runIO()
        held.runMain()
        #expect(state.displays.first { $0.device.port == "dispext0" }?.status == .input(0x11))
    }

    @Test func aLaterUnconfirmedSwitchDoesNotHideAFailureInTheSamePreset() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let failing = FakeDevice("A-1-1", port: "dispext0")
        failing.writeSucceeds = false
        let silent = FakeDevice("B-2-2", port: "dispext1")
        silent.goesSilentAfterWrite = true
        let queue = QueuedIO()
        let state = makeState(FakeSource([failing, silent]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.apply(Preset(name: "Both", targets: ["A-1-1": 0x11, "B-2-2": 0x11]))
        queue.drain() // the summary first, then each display's result
        #expect(state.lastAction?.contains("Couldn’t send") == true)
        state.setInput(0x12, on: "B-2-2") // a new switch of its own may say something else again
        queue.drain()
        #expect(state.lastAction?.contains("can’t be confirmed") == true)
    }

    @Test func anOlderActionsLateFailureDoesNotHideANewerActionsResult() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let failing = FakeDevice("A-1-1", port: "dispext0")
        failing.writeSucceeds = false
        let silent = FakeDevice("B-2-2", port: "dispext1")
        silent.goesSilentAfterWrite = true
        let queue = QueuedIO()
        let state = makeState(FakeSource([failing, silent]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1")
        state.setInput(0x11, on: "B-2-2") // a new action before the first one's failure arrives
        queue.drain()
        #expect(state.lastAction?.contains("can’t be confirmed") == true)
    }

    @Test func anOlderActionsLateResultDoesNotReplaceANewerActionsFailure() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let ignoring = FakeDevice("A-1-1", port: "dispext0")
        ignoring.ignoresWrites = true // its read-back comes 1.5 s later and says it stayed
        let failing = FakeDevice("B-2-2", port: "dispext1")
        failing.writeSucceeds = false
        let queue = QueuedIO()
        let state = makeState(FakeSource([ignoring, failing]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1")
        state.setInput(0x11, on: "B-2-2") // fails at once, before the first switch's read-back
        queue.drain()
        #expect(state.lastAction?.contains("Couldn’t send") == true)
    }

    @Test func anOlderActionsLateWarningDoesNotReplaceANewerPresetsSummary() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let ignoring = FakeDevice("A-1-1", port: "dispext0")
        ignoring.ignoresWrites = true // its read-back comes later and says it stayed
        let queue = QueuedIO()
        let state = makeState(FakeSource([ignoring]), sandbox: sandbox, executor: queue.executor)
        queue.drain()
        state.setInput(0x11, on: "A-1-1")
        state.apply(Preset(name: "Desk", targets: ["B-2-2": 0x11])) // B-2-2 isn't connected; its retry finds nothing
        queue.drain()
        #expect(state.lastAction == "Applied “Desk” (not found: B-2-2)")
    }

    @Test func aScanReadWithNoReplyDoesNotReplaceTheFallbackOfAPendingSwitch() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let monitor = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let held = HeldWork()
        let state = makeState(FakeSource([monitor]), sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain() // 0x0F confirmed
        state.refresh()
        held.runIO(); held.runMain() // the scan; its read is queued
        state.setInput(0x11, on: "A-1-1") // before the refresh read returns
        monitor.current = nil // the read gets no reply
        monitor.writeSucceeds = false // and the switch fails
        held.runIO(); held.runMain()
        #expect(state.displays.first?.status == .input(0x0F))
    }

    @Test func aRetryThatFindsOnlyTwinsAsksToReassign() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        let left = FakeDevice("A-1-1", port: "dispext0"), right = FakeDevice("A-1-1", port: "dispext1")
        source.devices = [left, right]
        state.apply(Preset(name: "Work", targets: ["A-1-1": 0x11]))
        #expect(left.writes.isEmpty && right.writes.isEmpty)
        #expect(state.lastAction?.contains("two identical displays") == true)
        #expect(state.lastAction?.contains("not found") == false)
    }

    @Test func refreshDuringTheRetryStillSwitchesTheReturnedDisplay() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        let late = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        source.devices = [late]
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11]))
        state.refresh()
        queue.drain()
        #expect(late.writes == [0x11])
    }

    @Test func aNewerPresetCancelsAnOlderRetry() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let here = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([here])
        let queue = QueuedIO()
        let state = makeState(source, sandbox: sandbox, executor: queue.executor)
        queue.drain()
        let late = FakeDevice("B-2-2", port: "dispext1", current: 0x0F)
        source.devices = [here, late]
        state.apply(Preset(name: "Old", targets: ["B-2-2": 0x11]))
        state.apply(Preset(name: "New", targets: ["A-1-1": 0x12]))
        queue.drain()
        #expect(late.writes.isEmpty)
        #expect(here.writes == [0x12])
    }

    @Test func ignoredSwitchIsReported() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", name: "Desk", current: 0x0F)
        device.ignoresWrites = true
        let state = makeState(FakeSource([device]), sandbox: sandbox)
        state.setInput(0x11, on: "A-1-1")
        #expect(state.displays[0].status == .input(0x0F))
        #expect(state.lastAction == "Desk didn’t switch to HDMI 1 (still on DisplayPort 1).")
    }

    @Test func silentMonitorIsUnconfirmed() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", name: "Desk", current: nil)
        let state = makeState(FakeSource([device]), sandbox: sandbox)
        #expect(state.displays[0].status == .failed)
        state.setInput(0x11, on: "A-1-1")
        #expect(device.writes == [0x11])
        #expect(state.lastAction?.contains("can’t be confirmed") == true)
    }

    @Test func hotPlugAndWakeRefresh() async {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let center = NotificationCenter()
        let workspace = NotificationCenter()
        let source = FakeSource([])
        source.inventory = DisplayInventory(ddcCount: 0, externalCount: 1)
        let state = makeState(source, sandbox: sandbox, center: center, workspace: workspace)
        #expect(state.displays.isEmpty)
        #expect(state.inventory.message?.contains("None of the external displays") == true)

        let desk = FakeDevice("A-1-1", port: "dispext0", name: "Desk")
        let side = FakeDevice("B-2-2", port: "dispext1", name: "Side")
        source.devices = [desk, side]
        source.inventory = nil
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await settle { state.displays.count == 2 }
        #expect(state.displays.map(\.key) == ["A-1-1", "B-2-2"])
        #expect(state.inventory.message == nil)

        // Unplugged (screen parameters change): the preset names it and no write reaches the old handle.
        source.devices = [side]
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await settle { state.displays.count == 1 }
        #expect(state.displays.map(\.key) == ["B-2-2"])
        state.apply(Preset(name: "P", targets: ["A-1-1": 0x11]))
        #expect(desk.writes.isEmpty)
        #expect(state.lastAction?.contains("not found: Desk") == true)

        // Gone after sleep (wake notification).
        source.devices = []
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await settle { state.displays.isEmpty }
        #expect(state.displays.isEmpty)
        state.apply(Preset(name: "Q", targets: ["B-2-2": 0x11]))
        #expect(side.writes.isEmpty)
        #expect(state.lastAction?.contains("not found: Side") == true)
    }

    @Test func duplicateAndTakenShortcutsAreReported() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let hotKeys = FakeHotKeys()
        hotKeys.taken = [UInt32(kVK_ANSI_K)]
        let state = makeState(FakeSource([]), sandbox: sandbox, hotKeys: hotKeys)
        let m = HotKey(keyCode: UInt32(kVK_ANSI_M), carbonModifiers: UInt32(cmdKey), label: "⌘M")
        let k = HotKey(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey), label: "⌘K")
        let a = Preset(name: "A", hotKey: m)
        let b = Preset(name: "B", hotKey: HotKey(keyCode: m.keyCode, carbonModifiers: m.carbonModifiers, label: "other"))
        let c = Preset(name: "C", hotKey: k)
        state.config.presets = [a, b, c]
        #expect(hotKeys.registered.map(\.label) == ["⌘M", "⌘K"])
        #expect(state.hotKeyProblems == [b.id: .duplicate, c.id: .unavailable])

        // Recording a shortcut pauses them all: no stale warnings meanwhile, and they come back on resume.
        state.hotKeysPaused = true
        #expect(state.hotKeyProblems.isEmpty)
        state.hotKeysPaused = false
        #expect(state.hotKeyProblems == [b.id: .duplicate, c.id: .unavailable])

        state.config.presets = [a]
        #expect(state.hotKeyProblems.isEmpty)
        state.hotKeysPaused = true
        #expect(hotKeys.registered.isEmpty)
        state.hotKeysPaused = false
        #expect(hotKeys.registered.map(\.label) == ["⌘M"])
    }

    /// Waits for observer hops (`Task { @MainActor }`) to run.
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }
}

@MainActor @Suite struct HotKeyCenterTests {
    /// The real Carbon registry: registering the same shortcut twice in one process is refused the second time,
    /// and re-registering releases the previous set.
    @Test func carbonRefusesInProcessDuplicate() {
        let center = HotKeyCenter()
        let key = HotKey(keyCode: UInt32(kVK_F15), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), label: "⌃⌥⌘F15")
        #expect(center.register([(key, {}), (key, {})]) == [1])
        #expect(center.register([(key, {})]).isEmpty)
        #expect(center.register([]).isEmpty)
    }
}

@MainActor @Suite struct LegacyNoticeTests {
    @Test func markerSetOldAppPresentShowsUntilDismissed() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        sandbox.defaults.set(true, forKey: "EasyKit.migrated")
        let state = makeState(FakeSource([]), sandbox: sandbox, oldAppInstalled: true)
        #expect(state.showsLegacyLoginNotice)
        state.dismissLegacyLoginNotice()
        #expect(!state.showsLegacyLoginNotice)
        let relaunched = makeState(FakeSource([]), sandbox: sandbox, oldAppInstalled: true)
        #expect(!relaunched.showsLegacyLoginNotice)
    }

    @Test func cleanAccountShowsNothing() {
        let sandbox = Sandbox()
        let state = makeState(FakeSource([]), sandbox: sandbox, oldAppInstalled: false)
        #expect(!state.showsLegacyLoginNotice)
    }

    @Test func migratedLegacyDataShowsNotice() {
        let sandbox = Sandbox()
        sandbox.defaults.set(true, forKey: LegacyNotice.migratedKey)
        let state = makeState(FakeSource([]), sandbox: sandbox, oldAppInstalled: false)
        #expect(state.showsLegacyLoginNotice)
    }

    @Test func detectsLegacyData() throws {
        let sandbox = Sandbox()
        let missing = sandbox.folder.appendingPathComponent("DisplaySwitcher")
        let old = "com.philipp.DisplaySwitcher.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: old) }
        #expect(!LegacyNotice.hasLegacyData(defaults: .standard, legacyFolder: missing, oldDomain: old))
        UserDefaults.standard.setPersistentDomain(["presets": 1], forName: old)
        #expect(LegacyNotice.hasLegacyData(defaults: .standard, legacyFolder: missing, oldDomain: old))
        UserDefaults.standard.removePersistentDomain(forName: old)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        #expect(LegacyNotice.hasLegacyData(defaults: .standard, legacyFolder: missing, oldDomain: old))
    }
}

/// The real migration from the old bundle ID, on scratch domains and folders.
@MainActor @Suite(.serialized) struct LegacyMigrationTests {
    @Test func mergesDefaultsMovesConfigAndKeepsNewData() throws {
        let sandbox = Sandbox()
        let old = "com.philipp.DisplaySwitcher.tests.\(UUID().uuidString)"
        let new = "de.sakros.EasyDisplaySwitcher.tests.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: old)
            UserDefaults.standard.removePersistentDomain(forName: new)
        }
        UserDefaults.standard.setPersistentDomain(["kept": "old", "onlyOld": 1], forName: old)
        UserDefaults.standard.setPersistentDomain(["kept": "new"], forName: new)
        let legacy = sandbox.folder.appendingPathComponent("DisplaySwitcher")
        let destination = sandbox.folder.appendingPathComponent("EasyDisplaySwitcher")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacy.appendingPathComponent("config.json"))

        #expect(try LegacyMigration.run(oldDomain: old, newDomain: new, folders: [.init(from: legacy, to: destination)]))
        let merged = UserDefaults.standard.persistentDomain(forName: new) ?? [:]
        #expect(merged["kept"] as? String == "new")
        #expect(merged["onlyOld"] as? Int == 1)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("config.json").path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(try !LegacyMigration.run(oldDomain: old, newDomain: new))
    }
}

@MainActor @Suite struct DiagnosticsFieldsTests {
    @Test func listDisplaysWithoutSerials() {
        let sandbox = Sandbox()
        let a = FakeDevice("GBT-10025-123456789", port: "dispext0", name: "AORUS FO32U2", protocol: .gigabyte, current: 2)
        let state = makeState(FakeSource([a]), sandbox: sandbox)
        let fields = AppServices.diagnosticsFields(state: state)
        let text = fields.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
        #expect(text.contains("Display dispext0: AORUS FO32U2, gigabyte, input 2"))
        #expect(text.contains("Presets: 1, shortcut problems 0"))
        #expect(text.contains("Updates: not set up"))
        // What --diagnose adds, from state the app already holds: model, known input codes, shortcut registration.
        #expect(text.contains("Display dispext0 inputs: model GBT-10025, codes 0 1 2 3"))
        #expect(text.contains("Shortcuts: 1 set, 1 registered, paused no"))
        #expect(text.contains("HotKey register ⌃⌥⌘F13: "))
        #expect(!text.contains("123456789"))
    }
}

extension DiagnosticsFieldsTests {
    @Test func capabilitiesResultIsReported() {
        let sandbox = Sandbox()
        let silent = FakeDevice("A-1-1", port: "dispext0", name: "Silent")
        let answering = FakeDevice("B-2-2", port: "dispext1", name: "Answering")
        answering.caps = "vcp(60(0F 11))"
        let gigabyte = FakeDevice("GBT-3-3", port: "dispext2", name: "AORUS", protocol: .gigabyte, current: 2)
        let state = makeState(FakeSource([silent, answering, gigabyte]), sandbox: sandbox)
        let text = AppServices.diagnosticsFields(state: state).map { "\($0.label): \($0.value)" }.joined(separator: "\n")
        #expect(text.contains("Display dispext0 capabilities: no reply"))
        #expect(text.contains("Display dispext1 capabilities: input codes 15 17"))
        #expect(text.contains("Display dispext2 capabilities: not used (gigabyte)"))
    }
}

@Suite struct DiagnoseCommandTests {
    @Test func modelDropsTheSerial() {
        #expect(DiagnoseCommand.model(of: "GBT-10025-16843009") == "GBT-10025")
        #expect(DiagnoseCommand.model(of: "port-dispext0") == "port-dispext0")
    }

    @MainActor @Test func hotKeyCallbackFiresThroughTheCarbonHandler() {
        #expect(DiagnoseCommand.hotKeyCallbackCheck() == "HotKey callback ⌃⌥⌘F13: fired")
    }
}

/// Twins re-keying, the fallback input and the panel message.
@MainActor @Suite struct ReKeyAndFallbackTests {
    @Test func aRenamedMonitorKeepsItsNameWhenATwinArrives() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let original = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([original])
        let state = makeState(source, sandbox: sandbox)
        state.config.displays["A-1-1"]!.customName = "Desk"
        source.devices = [original, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)]
        state.refresh()
        #expect(state.displayName("A-1-1@dispext0") == "Desk")
        #expect(state.displayName("A-1-1@dispext1") != "Desk") // the new twin is another monitor
        #expect(state.config.displays["A-1-1"]?.customName == "") // the name moved: no second "Desk" to pick
    }

    @Test func aRenamedMonitorKeepsItsNameWhenATwinIsThereAtTheNextLaunch() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let original = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let first = makeState(FakeSource([original]), sandbox: sandbox)
        first.config.displays["A-1-1"]!.customName = "Desk"
        // Quit, connect the twin, launch again: no scan of this run saw the monitor alone.
        let state = makeState(FakeSource([original, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)]), sandbox: sandbox)
        #expect(state.displayName("A-1-1@dispext0") == "Desk")
        #expect(state.displayName("A-1-1@dispext1") != "Desk")
        #expect(state.config.displays["A-1-1"]?.customName == "")
    }

    @Test func theGeneratedProductNameFollowsTheMonitor() {
        let sandbox = Sandbox()
        var saved = Config()
        // Saved by a launch in another language (the fallback name is localized) or before the monitor named itself.
        saved.displays["A-1-1"] = DisplayConfig(key: "A-1-1", productName: "Display (dispext0)", customName: "")
        sandbox.store.save(saved)
        let state = makeState(FakeSource([FakeDevice("A-1-1", port: "dispext0", name: "Bildschirm (dispext0)")]), sandbox: sandbox)
        #expect(state.config.displays["A-1-1"]?.productName == "Bildschirm (dispext0)")
    }

    @Test func aRetryOfAMonitorThatTurnsOutGigabyteSendsTheTranslatedCode() {
        let sandbox = Sandbox()
        var saved = Config()
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: InputNames.defaults(for: .mccs),
                                                  inputProtocol: .mccs)
        saved.presets = [Preset(name: "Old", targets: ["GBT-1-1": 0x11])] // HDMI 1 in MCCS
        sandbox.store.save(saved)
        let source = FakeSource([])
        let state = makeState(source, sandbox: sandbox)
        let monitor = FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 2)
        source.devices = [monitor] // connected, but not yet scanned when the preset is applied
        state.apply(state.config.presets[0])
        #expect(monitor.writes == [InputNames.gigabyteValue(forMCCS: 0x11)!])
    }

    @Test func gigabyteMigrationKeepsRenamedAndHiddenInputs() {
        let sandbox = Sandbox()
        var saved = Config()
        var inputs = InputNames.defaults(for: .mccs)
        inputs[inputs.firstIndex { $0.code == 0x11 }!].name = "Console"
        inputs[inputs.firstIndex { $0.code == 0x12 }!].hidden = true
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: inputs, inputProtocol: .mccs)
        sandbox.store.save(saved)
        let state = makeState(FakeSource([FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 0),
                                          FakeDevice("GBT-1-1", port: "dispext1", protocol: .gigabyte, current: 0)]),
                              sandbox: sandbox)
        for key in ["GBT-1-1", "GBT-1-1@dispext0", "GBT-1-1@dispext1"] {
            let migrated = state.config.displays[key]?.inputs ?? []
            #expect(migrated.first { $0.code == 0 }?.name == "Console") // HDMI 1
            #expect(migrated.first { $0.code == 1 }?.hidden == true) // HDMI 2
            #expect(migrated.first { $0.code == 2 }?.name == InputNames.name(2, protocol: .gigabyte)) // generated name
        }
    }

    @Test func everySavedStepOfAGigabyteMigrationHasItsPresetsTranslated() {
        let sandbox = Sandbox()
        var saved = Config()
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: InputNames.defaults(for: .mccs),
                                                  inputProtocol: .mccs)
        saved.presets = [Preset(name: "P", targets: ["GBT-1-1": 0x11])]
        sandbox.store.save(saved)
        let held = HeldWork()
        let state = makeState(FakeSource([FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 0),
                                          FakeDevice("GBT-1-1", port: "dispext1", protocol: .gigabyte, current: 0)]),
                              sandbox: sandbox, executor: held.executor)
        // Each value is saved as it is set: one a quit can leave on disk must not pair Gigabyte with MCCS targets.
        var steps: [Config] = []
        let watch = state.$config.sink { steps.append($0) }
        held.runIO(); held.runMain()
        watch.cancel()
        let migrated = steps.filter { $0.displays["GBT-1-1"]?.inputProtocol == .gigabyte }
        #expect(!migrated.isEmpty)
        for config in migrated { #expect(config.presets.first?.targets["GBT-1-1"] == 0) } // HDMI 1
    }

    @Test func aTwinWhoseProbeFailedGetsTheInputsItCanSwitch() {
        let sandbox = Sandbox()
        var saved = Config()
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: InputNames.defaults(for: .gigabyte),
                                                  inputProtocol: .gigabyte)
        sandbox.store.save(saved)
        // The first unit's vendor probe timed out on this scan: it is driven with MCCS codes.
        let state = makeState(FakeSource([FakeDevice("GBT-1-1", port: "dispext0", current: 0x11),
                                          FakeDevice("GBT-1-1", port: "dispext1", protocol: .gigabyte, current: 0)]),
                              sandbox: sandbox)
        #expect(state.config.displays["GBT-1-1@dispext0"]?.inputProtocol == .mccs)
        #expect(state.visibleInputs(for: "GBT-1-1@dispext0").contains { $0.code == 0x11 })
        #expect(state.config.displays["GBT-1-1@dispext1"]?.inputProtocol == .gigabyte)
    }

    @Test func aReadFromBeforeAPendingRefreshDoesNotSeedBackToMac() {
        let sandbox = Sandbox() // first launch
        let first = FakeDevice("A-1-1", port: "dispext0", current: 0x11)
        let source = FakeSource([first])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the first scan is applied and its read queued
        source.devices = [first, FakeDevice("A-1-1", port: "dispext1", current: 0x0F)] // a twin arrives
        state.refresh()
        held.runIO()
        held.runMain() // the read lands before the twin's scan: it would seed a plain key both twins share
        #expect(state.config.presets.isEmpty)
        held.runIO(); held.runMain()
        #expect(state.config.presets.first?.targets == ["A-1-1@dispext0": 0x11, "A-1-1@dispext1": 0x0F])
    }

    @Test func aSupersededReadStillSeedsWhenTheNewerReadGetsNoReply() {
        let sandbox = Sandbox() // first launch
        let first = FakeDevice("A-1-1", port: "dispext0", current: 0x11)
        let source = FakeSource([first])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the first scan is applied and its read queued
        state.refresh() // opening the panel asks for another scan before the read is back
        held.runIO() // the first read confirms HDMI 1
        first.current = nil // the newer read gets no reply
        held.runMain(); held.runIO(); held.runMain()
        #expect(state.config.presets.first?.targets == ["A-1-1": 0x11])
    }

    @Test func backToMacKeepsTheFirstInputReadWhenANewerReadSeesAnotherOne() {
        let sandbox = Sandbox() // first launch
        let first = FakeDevice("A-1-1", port: "dispext0", current: 0x11)
        let source = FakeSource([first])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the first scan is applied and its read queued
        state.refresh()
        held.runIO() // the first read: the Mac's input, HDMI 1
        first.current = 0x0F // the user switched away before the newer scan's read
        held.runMain(); held.runIO(); held.runMain()
        #expect(state.config.presets.first?.targets == ["A-1-1": 0x11])
    }

    @Test func aReadInOldCodesIsDroppedWhenTheMonitorTurnsOutGigabyte() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([FakeDevice("GBT-1-1", port: "dispext0", current: 0x11)]) // its probe failed
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain()
        var read: DisplayStatus?
        state.readCurrentInput(of: "GBT-1-1") { status, _ in read = status }
        source.devices = [FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 0)]
        state.refresh()
        held.runIO()
        held.runMain(reversed: true) // the scan lands first, then the MCCS reply (0x11, HDMI 1)
        #expect(read == .failed) // not 0x11, which Settings would add as Gigabyte input 17
        #expect(state.displays[0].status != .input(0x11))
    }

    @Test func aSwitchsReadBackInOldCodesIsDroppedWhenTheMonitorTurnsOutGigabyte() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let source = FakeSource([FakeDevice("GBT-1-1", port: "dispext0", current: 0x0F)]) // its probe failed
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain()
        state.setInput(0x11, on: "GBT-1-1")
        held.runIO() // the MCCS write; its read-back is queued
        source.devices = [FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 0)]
        state.refresh()
        held.runIO()
        held.runMain(reversed: true) // the scan lands first, then the MCCS read-back (0x11, HDMI 1)
        #expect(state.displays[0].status != .input(0x11)) // not Gigabyte input 17
        held.runIO(); held.runMain()
        #expect(state.displays[0].status == .input(0))
    }

    @Test func aRetrySendsThePresetAsItWasApplied() {
        let sandbox = Sandbox()
        let here = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([here])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain()
        state.config.presets = [Preset(name: "P", targets: ["A-1-1": 0x11, "B-2-2": 0x11])]
        let late = FakeDevice("B-2-2", port: "dispext1", current: 0x0F)
        source.devices = [here, late]
        state.apply(state.config.presets[0]) // B-2-2 is missing: a retry scan is queued
        state.config.presets[0].targets["B-2-2"] = 0x12 // edited while the retry is pending
        held.runIO(); held.runMain(); held.runIO(); held.runMain()
        #expect(late.writes == [0x11])
    }

    @Test func gigabyteTwinsFromAnUnversionedRecordGetGigabyteInputs() {
        let sandbox = Sandbox()
        var saved = Config()
        // Saved before Gigabyte support: MCCS labels and no protocol.
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: InputNames.defaults(for: .mccs))
        sandbox.store.save(saved)
        let state = makeState(FakeSource([FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 0),
                                          FakeDevice("GBT-1-1", port: "dispext1", protocol: .gigabyte, current: 0)]),
                              sandbox: sandbox)
        for key in ["GBT-1-1@dispext0", "GBT-1-1@dispext1"] {
            #expect(state.config.displays[key]?.inputs.map(\.code) == InputNames.defaults(for: .gigabyte).map(\.code))
        }
    }

    @Test func aLegacyPlainTargetIsTranslatedWhenGigabyteTwinsArrive() {
        let sandbox = Sandbox()
        var saved = Config()
        saved.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputs: InputNames.defaults(for: .mccs),
                                                  inputProtocol: .mccs)
        saved.presets = [Preset(name: "Old", targets: ["GBT-1-1": 0x11])] // HDMI 1 in MCCS
        sandbox.store.save(saved)
        let stays = FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 2)
        let source = FakeSource([stays, FakeDevice("GBT-1-1", port: "dispext1", protocol: .gigabyte, current: 2)])
        let state = makeState(source, sandbox: sandbox)
        source.devices = [stays]
        state.refresh()
        state.apply(state.config.presets[0])
        #expect(stays.writes == [InputNames.gigabyteValue(forMCCS: 0x11)!])
    }

    @Test func readCurrentInputFollowsATwinsNewKey() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let original = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let source = FakeSource([original])
        let held = HeldWork()
        let state = makeState(source, sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain(); held.runIO(); held.runMain()
        var read: DisplayStatus?
        var readKey: String?
        state.readCurrentInput(of: "A-1-1") { status, key in read = status; readKey = key }
        source.devices = [original, FakeDevice("A-1-1", port: "dispext1", current: 0x12)]
        state.refresh()
        held.runIO() // the read and the scan
        held.runMain(reversed: true) // the scan lands first: the original is now A-1-1@dispext0
        #expect(read == .input(0x0F))
        #expect(readKey == "A-1-1@dispext0") // Settings adds a discovered code to this record, not the plain one
        #expect(state.displays.first { $0.device.port == "dispext0" }?.status == .input(0x0F))
    }

    @Test func aFailedSwitchAfterANoReplyRefreshFallsBackToTheLastInput() {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let state = makeState(FakeSource([device]), sandbox: sandbox)
        #expect(state.displays[0].status == .input(0x0F))
        device.current = nil // the next refresh gets no reply
        state.refresh()
        #expect(state.displays[0].status == .failed)
        device.writeSucceeds = false
        state.setInput(0x11, on: "A-1-1")
        #expect(state.displays[0].status == .input(0x0F))
    }

    @Test func theSameWarningAgainGetsItsOwnTime() async throws {
        let sandbox = Sandbox()
        sandbox.store.save(Config())
        let device = FakeDevice("A-1-1", port: "dispext0", current: 0x0F)
        let state = makeState(FakeSource([device]), sandbox: sandbox)
        state.flashDuration = 0.5
        device.writeSucceeds = false
        state.setInput(0x11, on: "A-1-1")
        let first = state.lastAction
        #expect(first != nil)
        try await Task.sleep(for: .milliseconds(350))
        state.setInput(0x11, on: "A-1-1") // the same failure again
        #expect(state.lastAction == first)
        try await Task.sleep(for: .milliseconds(300)) // the first warning's time is up, not the second's
        #expect(state.lastAction == first)
        try await Task.sleep(for: .milliseconds(400))
        #expect(state.lastAction == nil)
    }
}

@MainActor @Suite(.serialized) struct LegacyFolderTests {
    /// Scratch folders and domains: (legacy, destination, old domain, new domain).
    private func scratch(_ sandbox: Sandbox, destinationExists: Bool) throws -> (URL, URL, String, String) {
        let fm = FileManager.default
        let legacy = sandbox.folder.appendingPathComponent("DisplaySwitcher")
        let destination = sandbox.folder.appendingPathComponent("EasyDisplaySwitcher")
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        if destinationExists { try fm.createDirectory(at: destination, withIntermediateDirectories: true) }
        try Data("old".utf8).write(to: legacy.appendingPathComponent("config.json"))
        return (legacy, destination, "com.philipp.DisplaySwitcher.tests.\(UUID().uuidString)",
                "de.sakros.EasyDisplaySwitcher.tests.\(UUID().uuidString)")
    }

    @Test func anEmptyNewFolderStillGetsTheOldConfig() throws {
        let sandbox = Sandbox()
        let (legacy, destination, old, new) = try scratch(sandbox, destinationExists: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: old); UserDefaults.standard.removePersistentDomain(forName: new) }
        try LegacyNotice.migrate(oldDomain: old, newDomain: new, legacy: legacy, destination: destination, defaults: sandbox.defaults)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("config.json").path))
        #expect(sandbox.defaults.bool(forKey: LegacyNotice.migratedKey))
    }

    @Test func anEarlierMarkerDoesNotStrandTheOldConfig() throws {
        let sandbox = Sandbox()
        let (legacy, destination, old, new) = try scratch(sandbox, destinationExists: true)
        defer { UserDefaults.standard.removePersistentDomain(forName: old); UserDefaults.standard.removePersistentDomain(forName: new) }
        // An earlier build ran the migration (marker set) and quit before it saved a configuration.
        UserDefaults.standard.setPersistentDomain(["EasyKit.migrated": true], forName: new)
        try LegacyNotice.migrate(oldDomain: old, newDomain: new, legacy: legacy, destination: destination, defaults: sandbox.defaults)
        #expect(try String(contentsOf: destination.appendingPathComponent("config.json"), encoding: .utf8) == "old")
    }

    @Test func aMissingNewFolderGetsTheWholeOldOne() throws {
        let sandbox = Sandbox()
        let (legacy, destination, old, new) = try scratch(sandbox, destinationExists: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: old); UserDefaults.standard.removePersistentDomain(forName: new) }
        try LegacyNotice.migrate(oldDomain: old, newDomain: new, legacy: legacy, destination: destination, defaults: sandbox.defaults)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("config.json").path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test func aNewConfigIsNeverReplaced() throws {
        let sandbox = Sandbox()
        let (legacy, destination, _, _) = try scratch(sandbox, destinationExists: true)
        try Data("new".utf8).write(to: destination.appendingPathComponent("config.json"))
        #expect(try !LegacyNotice.moveLegacyFolder(legacy: legacy, destination: destination))
        #expect(try String(contentsOf: destination.appendingPathComponent("config.json"), encoding: .utf8) == "new")
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("config.json").path)) // kept for recovery
    }

    // MARK: LG alternate method

    /// The setup found in the field: an LG on standard codes, LG values added by hand, a preset on a standard port
    /// and the seeded Back to Mac on the 0x00 the monitor reports.
    private func lgSetup(_ sandbox: Sandbox) -> (AppState, FakeSource, FakeDevice) {
        var saved = Config()
        var inputs = InputNames.defaults(for: .mccs)
        inputs.append(InputLabel(code: 0x00, name: "Input 0x00", hidden: true))
        inputs.append(InputLabel(code: 0xD0, name: "This Mac"))
        saved.displays["GSM-1-1"] = DisplayConfig(key: "GSM-1-1", productName: "LG HDR 4K", inputs: inputs, inputProtocol: .mccs)
        saved.presets = [Preset(name: "PC", targets: ["GSM-1-1": 0x12]), Preset(name: "Back to Mac", targets: ["GSM-1-1": 0x00])]
        sandbox.store.save(saved)
        let monitor = FakeDevice("GSM-1-1", port: "dispext1", name: "LG HDR 4K", current: nil)
        let source = FakeSource([monitor])
        return (makeState(source, sandbox: sandbox), source, monitor)
    }

    @Test func pickingLGSwapsInputsTranslatesPresetsAndRescans() {
        let sandbox = Sandbox()
        let (state, source, monitor) = lgSetup(sandbox)
        let scans = source.scans
        state.setInputProtocol(.lg, for: "GSM-1-1")
        let display = state.config.displays["GSM-1-1"]!
        #expect(display.inputProtocol == .lg)
        #expect(display.inputs.map(\.code) == [0x90, 0x91, 0xD0, 0xD1, 0xD2])
        #expect(display.inputs.first { $0.code == 0xD0 }?.name == "This Mac") // the user's own LG entry
        #expect(state.config.presets.map { $0.targets["GSM-1-1"] } == [0x91, 0x00]) // HDMI 2; 0x00 has no LG twin
        #expect(source.scans == scans + 1)
        #expect(source.lastChosen == ["GSM-1-1": .lg])
        #expect(monitor.inputProtocol == .lg)
        state.apply(state.config.presets[0])
        #expect(monitor.writes == [0x91])
        // The pick is saved: the next launch scans with it.
        #expect(sandbox.store.load().chosenProtocols == ["GSM-1-1": .lg])
    }

    @Test func goingBackToStandardTranslatesBack() {
        let sandbox = Sandbox()
        let (state, _, monitor) = lgSetup(sandbox)
        state.setInputProtocol(.lg, for: "GSM-1-1")
        state.setInputProtocol(.mccs, for: "GSM-1-1")
        #expect(state.config.displays["GSM-1-1"]?.inputProtocol == .mccs)
        #expect(state.config.displays["GSM-1-1"]?.inputs.map(\.code) == InputNames.defaults(for: .mccs).map(\.code))
        #expect(state.config.presets.map { $0.targets["GSM-1-1"] } == [0x12, 0x00])
        #expect(monitor.inputProtocol == .mccs)
    }

    @Test func aGigabyteMonitorCantBeSetToLG() {
        let sandbox = Sandbox()
        let monitor = FakeDevice("GBT-1-1", port: "dispext0", protocol: .gigabyte, current: 2)
        let state = makeState(FakeSource([monitor]), sandbox: sandbox)
        state.setInputProtocol(.lg, for: "GBT-1-1")
        #expect(state.config.displays["GBT-1-1"]?.inputProtocol == .gigabyte)
        #expect(monitor.inputProtocol == .gigabyte)
    }

    @Test func capabilityCodesDontLandInAnLGList() {
        let sandbox = Sandbox()
        let held = HeldWork()
        let monitor = FakeDevice("GSM-1-1", port: "dispext1", current: nil)
        monitor.caps = "vcp(60( 11 12 0F 00))"
        let state = makeState(FakeSource([monitor]), sandbox: sandbox, executor: held.executor)
        held.runIO(); held.runMain() // the scan is applied; the read and the capabilities probe are queued
        held.runIO() // both run: their standard-code results wait on main
        state.setInputProtocol(.lg, for: "GSM-1-1") // picked before those results land
        held.runMain()
        held.runIO(); held.runMain() // the scan with LG's method
        #expect(state.config.displays["GSM-1-1"]?.inputs.map(\.code) == [0x90, 0x91, 0xD0, 0xD1, 0xD2])
    }

    @Test func anLGSwitchSaysNothingUnlessTheSendFails() {
        let sandbox = Sandbox()
        let (state, _, monitor) = lgSetup(sandbox)
        state.setInputProtocol(.lg, for: "GSM-1-1")
        state.lastAction = nil
        state.setInput(0x91, on: "GSM-1-1") // sent, the monitor doesn't report its input: normal for LG
        #expect(state.lastAction == nil)
        monitor.writeSucceeds = false
        state.setInput(0xD0, on: "GSM-1-1")
        #expect(state.lastAction?.contains("Couldn’t send") == true)
    }
}
