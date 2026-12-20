import Foundation
import Testing
@testable import EasyDisplaySwitcher

// LG's alternate input method (VCP 0xF4 from source address 0x50), ported from PR #5 by Marcel Gongora.

@MainActor @Suite struct LGSwitchingMethodTests {
    /// The setup found in the field: an LG on standard codes, an LG value added by hand, a preset on a standard port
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

    @Test func pickingLGSwapsInputsTranslatesPresetsAndRescans() throws {
        let sandbox = Sandbox()
        let (state, source, monitor) = lgSetup(sandbox)
        let scans = source.scans
        state.setInputProtocol(.lg, for: "GSM-1-1")
        let display = try #require(state.config.displays["GSM-1-1"])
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
        #expect(try sandbox.store.load()?.chosenProtocols == ["GSM-1-1": .lg])
    }

    @Test func goingBackToStandardTranslatesBack() {
        let sandbox = Sandbox()
        let (state, source, monitor) = lgSetup(sandbox)
        state.setInputProtocol(.lg, for: "GSM-1-1")
        state.setInputProtocol(.mccs, for: "GSM-1-1")
        #expect(state.config.displays["GSM-1-1"]?.inputProtocol == .mccs)
        #expect(state.config.displays["GSM-1-1"]?.inputs.map(\.code) == InputNames.defaults(for: .mccs).map(\.code))
        #expect(state.config.presets.map { $0.targets["GSM-1-1"] } == [0x12, 0x00])
        #expect(source.lastChosen == ["GSM-1-1": .mccs])
        #expect(monitor.inputProtocol == .mccs)
    }

    @Test func aRenamedPortKeepsItsNameAndHiddenStateAcrossMethods() {
        let sandbox = Sandbox()
        let (state, _, _) = lgSetup(sandbox)
        state.config.displays["GSM-1-1"]?.inputs = [InputLabel(code: 0x11, name: "PC"), InputLabel(code: 0x12, name: "HDMI 2", hidden: true)]
        state.setInputProtocol(.lg, for: "GSM-1-1")
        let inputs = state.config.displays["GSM-1-1"]?.inputs ?? []
        #expect(inputs.first { $0.code == 0x90 }?.name == "PC")
        #expect(inputs.first { $0.code == 0x91 }?.hidden == true)
        #expect(inputs.first { $0.code == 0xD0 }?.hidden == false)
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
        held.runIO(); held.runMain() // the scan is applied; the capabilities probe and the read are queued
        held.runIO() // both run: their standard-code results wait on main
        state.setInputProtocol(.lg, for: "GSM-1-1") // picked before those results land
        held.runMain()
        held.runIO(); held.runMain() // the scan with LG's method
        held.runIO(); held.runMain()
        #expect(state.config.displays["GSM-1-1"]?.inputs.map(\.code) == [0x90, 0x91, 0xD0, 0xD1, 0xD2])
    }

    @Test func anLGSwitchSaysNothingUnlessTheSendFails() {
        let sandbox = Sandbox()
        let (state, _, monitor) = lgSetup(sandbox)
        state.setInputProtocol(.lg, for: "GSM-1-1")
        state.lastAction = nil
        state.setInput(0x91, on: "GSM-1-1") // sent; the monitor doesn't report its input: normal for LG
        #expect(state.lastAction == nil)
        monitor.writeSucceeds = false
        state.setInput(0xD0, on: "GSM-1-1")
        #expect(state.lastAction?.contains("Couldn’t send") == true)
    }

    @Test func aStandardMonitorStillSaysTheSwitchIsUnconfirmed() {
        let sandbox = Sandbox()
        let (state, _, _) = lgSetup(sandbox)
        state.lastAction = nil
        state.setInput(0x12, on: "GSM-1-1")
        #expect(state.lastAction?.contains("can’t be confirmed") == true)
    }

    @Test func aPortKeySetBackToStandardIsntOverriddenByTheModelKey() {
        var config = Config()
        config.displays["GSM-1-1"] = DisplayConfig(key: "GSM-1-1", productName: "LG", inputProtocol: .lg)
        config.displays["GSM-1-1@dispext1"] = DisplayConfig(key: "GSM-1-1@dispext1", productName: "LG", inputProtocol: .mccs)
        config.displays["GBT-1-1"] = DisplayConfig(key: "GBT-1-1", productName: "AORUS", inputProtocol: .gigabyte)
        config.displays["DEL-1-1"] = DisplayConfig(key: "DEL-1-1", productName: "Dell")
        #expect(config.chosenProtocols == ["GSM-1-1": .lg, "GSM-1-1@dispext1": .mccs, "DEL-1-1": .mccs])
        let chosen = config.chosenProtocols
        #expect(InputProtocol.resolved(detected: .mccs, baseKey: "GSM-1-1", port: "dispext1", chosen: chosen) == .mccs)
        #expect(InputProtocol.resolved(detected: .mccs, baseKey: "GSM-1-1", port: "dispext0", chosen: chosen) == .lg)
    }
}

@Suite(.serialized) struct LGInputTests {
    @Test func packetsMatchM1ddc() {
        // m1ddc `set input-alt 208`: 84 03 F4 00 D0, checksum 0x6E ^ 0x50 ^ every byte before it.
        #expect(DDCDevice.packet([0x03, 0xF4, 0x00, 0xD0], address: 0x50) == [0x84, 0x03, 0xF4, 0x00, 0xD0, 0x9D])
        // The standard path is unchanged: VCP 0x60 = 0x0F from 0x51.
        #expect(DDCDevice.packet([0x03, 0x60, 0x00, 0x0F], address: 0x51) == [0x84, 0x03, 0x60, 0x00, 0x0F, 0xD7])
    }

    /// `key`: a model of its own for a test that reads, since a model that didn't answer isn't read again.
    private func device(_ chosen: [String: InputProtocol], port: String = "dispext1", key: String = "GSM-30544-1",
                        timesOut: Bool = false, reply: [UInt8]? = nil)
        -> (DDCDevice, sends: () -> [([UInt8], UInt32)], receives: () -> [UInt32]) {
        let device = DDCDevice(key: key, productName: "LG HDR 4K", port: port, vendor: "GSM", service: NSObject())
        device.apply(chosen: chosen)
        var sends: [([UInt8], UInt32)] = [], receives: [UInt32] = []
        // Like the LG this was found on: no reply on the alternate address (all zeros).
        device.testTransport = (send: { sends.append(($0, $1)); return .sent },
                                receive: { count, address in
                                    receives.append(address)
                                    return timesOut ? .timedOut : .reply(reply ?? [UInt8](repeating: 0, count: count))
                                })
        return (device, { sends }, { receives })
    }

    @Test func lgSwitchesWithF4FromTheAlternateAddress() {
        let (device, sends, _) = device(["GSM-30544-1": .lg])
        #expect(device.inputProtocol == .lg)
        #expect(device.writeInput(0xD1) == .sent)
        #expect(sends().map(\.0) == [[0x03, 0xF4, 0x00, 0xD1], [0x03, 0xF4, 0x00, 0xD1]]) // sent twice
        #expect(sends().allSatisfy { $0.1 == 0x50 })
    }

    @Test func lgReadsOnTheAlternateAddressAndGivesUpAfterTwoTries() {
        let (device, sends, receives) = device(["GSM-2-2": .lg], key: "GSM-2-2")
        guard case .failed = device.readInput() else { Issue.record("expected .failed"); return }
        #expect(sends().map(\.0) == [[0x01, 0xF4], [0x01, 0xF4]])
        #expect(sends().allSatisfy { $0.1 == 0x50 })
        #expect(receives() == [0x50, 0x50])
        // The model didn't answer: a later scan's device for it doesn't ask again.
        let (rescanned, again, _) = self.device(["GSM-2-2": .lg], key: "GSM-2-2")
        guard case .failed = rescanned.readInput() else { Issue.record("expected .failed"); return }
        #expect(again().isEmpty)
    }

    @Test func anLGThatAnswersIsRead() {
        // A valid Get VCP reply for 0xF4: current 0x0091 (HDMI 2); checksum 0x50 ^ every byte before it.
        var reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0xF4, 0x00, 0x00, 0xFF, 0x00, 0x91]
        reply.append(reply.reduce(0x50, ^))
        let (device, _, _) = device(["GSM-4-4": .lg], key: "GSM-4-4", reply: reply + [0])
        guard case .value(let current, _) = device.readInput() else { Issue.record("expected a value"); return }
        #expect(current == 0x91)
    }

    @Test func aTimedOutLGReadIsAskedAgain() {
        // A timeout (the monitor left this Mac) says nothing about the model.
        let (device, _, _) = device(["GSM-3-3": .lg], key: "GSM-3-3", timesOut: true)
        _ = device.readInput()
        let (rescanned, sends, _) = self.device(["GSM-3-3": .lg], key: "GSM-3-3")
        _ = rescanned.readInput()
        #expect(sends().count == 2)
    }

    @Test func aDetectedGigabyteProtocolStays() {
        #expect(InputProtocol.resolved(detected: .gigabyte, baseKey: "GBT-1-1", port: "dispext0", chosen: ["GBT-1-1": .lg]) == .gigabyte)
        #expect(InputProtocol.resolved(detected: .mccs, baseKey: "X-1-1", port: "dispext0", chosen: ["X-1-1": .gigabyte]) == .mccs)
    }

    @Test func standardInputWriteUsesAddress0x51() {
        let (device, sends, _) = device([:])
        #expect(device.inputProtocol == .mccs)
        device.writeInput(0x0F)
        #expect(sends().map(\.0).first == [0x03, 0x60, 0x00, 0x0F])
        #expect(sends().allSatisfy { $0.1 == 0x51 })
    }

    @Test func aPortKeyPickWinsOverTheModelKey() {
        let (onPort, _, _) = device(["GSM-30544-1": .mccs, "GSM-30544-1@dispext1": .lg])
        #expect(onPort.inputProtocol == .lg)
        let (otherPort, _, _) = device(["GSM-30544-1@dispext1": .lg], port: "dispext0")
        #expect(otherPort.inputProtocol == .mccs)
    }

    @Test func onlyOneToOnePortsTranslate() {
        #expect(InputNames.translate(0x0F, from: .mccs, to: .lg) == 0xD0)
        #expect(InputNames.translate(0x12, from: .mccs, to: .lg) == 0x91)
        #expect(InputNames.translate(0x1B, from: .mccs, to: .lg) == nil) // USB-C is 0xD1 or 0xD2 by model
        #expect(InputNames.translate(0x90, from: .lg, to: .mccs) == 0x11)
        #expect(InputNames.translate(0x11, from: .mccs, to: .gigabyte) == 0)
        #expect(InputNames.translate(0x13, from: .mccs, to: .gigabyte) == nil)
    }

    @Test func lgInputsAreNamedFromLGsTable() {
        #expect(InputNames.defaults(for: .lg).map(\.name) == ["HDMI 1", "HDMI 2", "DisplayPort 1", "DisplayPort 2 / USB-C", "USB-C"])
        #expect(InputNames.name(0x91, protocol: .lg) == "HDMI 2")
        #expect(InputNames.defaults(for: .gigabyte).map(\.code) == [0, 1, 2, 3])
    }
}
