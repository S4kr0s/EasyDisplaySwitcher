import EasyKit
import Foundation
import Testing
@testable import EasyDisplaySwitcher

@Suite struct DisplayKeysTests {
    @Test func uniqueDevicesKeepTheirBaseKey() {
        let entries = DisplayKeys.assign([("GBT-1-1", "dispext0"), ("PHL-2-2", "dispext1")])
        #expect(entries.map(\.key) == ["GBT-1-1", "PHL-2-2"])
    }

    @Test func identicalDevicesAreQualifiedByPort() {
        let entries = DisplayKeys.assign([("DEL-1-?", "dispext0"), ("DEL-1-?", "dispext1")])
        #expect(entries.map(\.key) == ["DEL-1-?@dispext0", "DEL-1-?@dispext1"])
    }

    @Test func aSerialThatLooksLikeAPortKeyGetsAKeyOfItsOwn() {
        let entries = DisplayKeys.assign([("DEL-1-S", "dispext0"), ("DEL-1-S", "dispext1"), ("DEL-1-S@dispext0", "dispext2")])
        #expect(Set(entries.map(\.key)).count == 3)
        #expect(DisplayKeys.resolve("DEL-1-S@dispext0", in: entries) == .found("DEL-1-S@dispext0"))
        #expect(entries[0].key == "DEL-1-S@dispext0" && entries[0].port == "dispext0")
    }

    @Test func aBaseKeyNeverLooksLikeAPortKey() {
        // An EDID serial is free text: "S@dispext0" would make a lone monitor's plain key read as a twin's.
        let key = DDCDevice.baseKey(vendor: "DEL", model: "1", serial: "S@dispext0")
        #expect(!key.contains("@") && DisplayKeys.split(key) == nil)
        #expect(DDCDevice.baseKey(vendor: "", model: "1", serial: "X") == "?-1-X")
        // Any other serial keeps its key, so saved settings and presets still find the monitor.
        #expect(DDCDevice.baseKey(vendor: "DEL", model: "1", serial: "S@home") == "DEL-1-S@home")
    }

    @Test func oneThenTwoThenOneInAnotherOrder() {
        let one = DisplayKeys.assign([("DEL-1-?", "dispext0")])
        #expect(DisplayKeys.resolve("DEL-1-?", in: one) == .found("DEL-1-?"))

        let two = DisplayKeys.assign([("DEL-1-?", "dispext1"), ("DEL-1-?", "dispext0")])
        #expect(DisplayKeys.resolve("DEL-1-?", in: two) == .ambiguous)
        #expect(DisplayKeys.resolve("DEL-1-?@dispext0", in: two) == .found("DEL-1-?@dispext0"))
        #expect(DisplayKeys.resolve("DEL-1-?@dispext1", in: two) == .found("DEL-1-?@dispext1"))

        // Only the second one stays: a qualified key still finds it, the other qualified key doesn't.
        let back = DisplayKeys.assign([("DEL-1-?", "dispext1")])
        #expect(DisplayKeys.resolve("DEL-1-?@dispext1", in: back) == .found("DEL-1-?"))
        #expect(DisplayKeys.resolve("DEL-1-?@dispext0", in: back) == .missing)
        #expect(DisplayKeys.resolve("DEL-1-?", in: back) == .found("DEL-1-?"))
    }

    @Test func aFormerTwinKeepsItsPortKeyWhenItHasSettings() {
        let alone = DisplayKeys.assign([("DEL-1-?", "dispext1")], known: ["DEL-1-?@dispext1"])
        #expect(alone.map(\.key) == ["DEL-1-?@dispext1"])
        // Another port has no settings of its own: the plain key, as for a monitor that was never a twin.
        let moved = DisplayKeys.assign([("DEL-1-?", "dispext2")], known: ["DEL-1-?@dispext1"])
        #expect(moved.map(\.key) == ["DEL-1-?"])
        #expect(DisplayKeys.resolve("DEL-1-?", in: alone) == .found("DEL-1-?@dispext1"))
        #expect(DisplayKeys.resolve("DEL-1-?@dispext0", in: alone) == .missing)
    }

    @Test func splitOnlyAcceptsPortSuffixes() {
        #expect(DisplayKeys.split("A-1-x@dispext3")! == ("A-1-x", "dispext3"))
        #expect(DisplayKeys.split("A-1-mail@home") == nil)
        #expect(DisplayKeys.split("A-1-2") == nil)
    }
}

@Suite struct DisplayInventoryTests {
    @Test func nothingConnected() {
        #expect(DisplayInventory().message?.contains("No external display found") == true)
        #expect(DisplayInventory(hasBuiltIn: true).message?.contains("Built-in displays") == true)
    }

    @Test func externalDisplayWithoutDDC() {
        let message = DisplayInventory(ddcCount: 0, externalCount: 1).message
        #expect(message?.contains("answers over DDC/CI") == true)
        #expect(message?.contains("DisplayLink") == true)
    }

    @Test func someUnreachable() {
        let inventory = DisplayInventory(ddcCount: 1, externalCount: 3)
        #expect(inventory.unreachableCount == 2)
        #expect(inventory.message?.hasPrefix("2 of 3") == true)
        #expect(inventory.message?.contains("AirPlay or Sidecar") == true)
    }

    @Test func allReachable() {
        #expect(DisplayInventory(ddcCount: 2, externalCount: 2).message == nil)
        // Core Graphics can lag behind IOKit right after plugging in.
        #expect(DisplayInventory(ddcCount: 2, externalCount: 1).message == nil)
    }
}

@Suite struct SwitchOutcomeTests {
    @Test func outcomes() {
        #expect(SwitchOutcome.evaluate(requested: 0x11, sent: false, readBack: nil) == .sendFailed)
        #expect(SwitchOutcome.evaluate(requested: 0x11, sent: true, readBack: .value(current: 0x11, max: 0)) == .switched)
        #expect(SwitchOutcome.evaluate(requested: 0x11, sent: true, readBack: .failed) == .unconfirmed)
        #expect(SwitchOutcome.evaluate(requested: 0x11, sent: true, readBack: .refused) == .unconfirmed)
        #expect(SwitchOutcome.evaluate(requested: 0x11, sent: true, readBack: .value(current: 0x0F, max: 0)) == .stayed(actual: 0x0F))
    }

    @Test func messages() {
        let name: (UInt16) -> String = { "code \($0)" }
        #expect(SwitchOutcome.switched.message(display: "A", requested: "HDMI 1", actual: name) == nil)
        #expect(SwitchOutcome.sendFailed.message(display: "A", requested: "HDMI 1", actual: name)?.contains("DDC/CI") == true)
        #expect(SwitchOutcome.stayed(actual: 15).message(display: "A", requested: "HDMI 1", actual: name)
            == "A didn’t switch to HDMI 1 (still on code 15).")
    }
}

@Suite struct ParsingTests {
    @Test func capabilityInputCodes() {
        let caps = "(prot(monitor)type(LCD)vcp(02 04 10 12 14(05 08 0B) 60(0F 11 12 1B) 62 D6(01 04))mccs_ver(2.1))"
        #expect(DDCDevice.inputCodes(fromCapabilities: caps) == [0x0F, 0x11, 0x12, 0x1B])
        #expect(DDCDevice.inputCodes(fromCapabilities: "vcp(02 10)") == [])
        #expect(DDCDevice.inputCodes(fromCapabilities: "vcp(60(0F 11") == [])
    }
}

@Suite struct LocaleTests {
    /// fr and ja have no translation: the UI is English, numbers and dates follow the user's region.
    @Test func untranslatedLanguagesKeepRegionalFormats() {
        let fr = MetricFormat.appLocale(language: "en", regionOf: Locale(identifier: "fr_FR"))
        #expect(fr.region?.identifier == "FR")
        #expect(fr.language.languageCode?.identifier == "en")
        #expect((1234.5).formatted(.number.locale(fr)).contains(",5"))
        let ja = MetricFormat.appLocale(language: "en", regionOf: Locale(identifier: "ja_JP"))
        #expect(ja.region?.identifier == "JP")
        #expect((3).formatted(.number.locale(ja)) == "3")
    }
}

@Suite struct DDCReadLoopTests {
    @Test func aReadTimeoutEndsTheRetries() {
        var sends = 0, receives = 0
        let (result, _) = DDCDevice.readVCP(0x60, subCode: nil, attempts: 4, send: { _ in sends += 1; return .sent },
                                            receive: { _ in receives += 1; return .timedOut }, pause: { _ in })
        guard case .failed = result else { Issue.record("expected .failed, got \(result)"); return }
        #expect(sends == 1 && receives == 1) // one multi-second timeout, not four
    }

    @Test func aTimedOutRepeatSaysThePortWentSilent() {
        var sends: [DDCDevice.SendResult] = [.sent, .timedOut]
        let result = DDCDevice.sendTwice(send: { sends.removeFirst() }, pause: { _ in })
        #expect(result == .sentThenSilent)
    }

    @Test func aTimedOutFirstSendIsNotRepeated() {
        var count = 0
        let result = DDCDevice.sendTwice(send: { count += 1; return .timedOut }, pause: { _ in })
        #expect(result == .failed && count == 1)
    }

    @Test func oneDeliveredSendIsEnough() {
        var sends: [DDCDevice.SendResult] = [.failed, .sent]
        #expect(DDCDevice.sendTwice(send: { sends.removeFirst() }, pause: { _ in }) == .sent)
        sends = [.sent, .failed]
        #expect(DDCDevice.sendTwice(send: { sends.removeFirst() }, pause: { _ in }) == .sent)
    }

    @Test func aSendTimeoutAfterANullMessageStillSaysRefused() {
        var sends: [DDCDevice.SendResult] = [.sent, .timedOut]
        let null: [UInt8] = [0x6E, 0x80, 0x50 ^ 0x6E ^ 0x80] + [UInt8](repeating: 0, count: 9)
        let (result, sawNull) = DDCDevice.readVCP(0x60, subCode: nil, attempts: 4, send: { _ in sends.removeFirst() },
                                                  receive: { _ in .reply(null) }, pause: { _ in })
        guard case .refused = result else { Issue.record("expected .refused, got \(result)"); return }
        #expect(sawNull)
    }

    @Test func aCapabilitiesTimeoutKeepsTheChunksAlreadyRead() {
        // One valid chunk at offset 0 holding "vcp(60(0F 21))", then the next request times out.
        let text = Array("vcp(60(0F 21))".utf8)
        var chunk: [UInt8] = [0x6E, UInt8(0x80 | (text.count + 3)), 0xE3, 0x00, 0x00] + text
        chunk.append(chunk.reduce(0x50, ^))
        var sends: [DDCDevice.SendResult] = [.sent, .timedOut]
        let caps = DDCDevice.readCapabilities(send: { _ in sends.removeFirst() }, receive: { _ in .reply(chunk) },
                                              pause: { _ in })
        #expect(caps.map(DDCDevice.inputCodes(fromCapabilities:)) == [0x0F, 0x21])
    }

    @Test func aMonitorThatTimedOutIsNotReadAgainUntilTheNextScanOrSwitch() {
        // A silent monitor on a fresh config: its capabilities probe times out, then its input is read.
        let device = DDCDevice(key: "DEL-1-1", productName: "Monitor", port: "dispext0", vendor: "DEL", service: NSObject())
        var sends = 0
        device.testTransport = (send: { _, _ in sends += 1; return .timedOut }, receive: { _, _ in .timedOut })
        #expect(device.capabilities() == nil)
        guard case .failed = device.readInput() else { Issue.record("expected .failed"); return }
        #expect(sends == 1) // one multi-second timeout on the shared queue, not two
        device.writeInput(0x11) // a switch the user asks for still tries
        #expect(sends == 2)
    }

    @Test func aDroppedReplyIsRetried() {
        var receives = 0
        let (result, _) = DDCDevice.readVCP(0x60, subCode: nil, attempts: 4, send: { _ in .sent },
                                            receive: { _ in receives += 1; return .failed }, pause: { _ in })
        guard case .failed = result else { Issue.record("expected .failed, got \(result)"); return }
        #expect(receives == 4)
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
                        timesOut: Bool = false)
        -> (DDCDevice, sends: () -> [([UInt8], UInt32)], receives: () -> [UInt32]) {
        let device = DDCDevice(key: key, productName: "LG HDR 4K", port: port, vendor: "GSM", service: NSObject())
        device.apply(chosen: chosen)
        var sends: [([UInt8], UInt32)] = []
        var receives: [UInt32] = []
        // Like the LG this was found on: no reply on the alternate address (all zeros).
        device.testTransport = (send: { sends.append(($0, $1)); return .sent },
                                receive: { count, address in
                                    receives.append(address)
                                    return timesOut ? .timedOut : .reply([UInt8](repeating: 0, count: count))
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
        #expect(receives() == [0x50, 0x50])
        // The model didn't answer: a later scan's device for it doesn't ask again.
        let (rescanned, again, _) = self.device(["GSM-2-2": .lg], key: "GSM-2-2")
        guard case .failed = rescanned.readInput() else { Issue.record("expected .failed"); return }
        #expect(again().isEmpty)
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
        #expect(InputProtocol.resolved(detected: .gigabyte, baseKey: "GBT-1-1", port: "dispext0",
                                       chosen: ["GBT-1-1": .lg]) == .gigabyte)
        #expect(InputProtocol.resolved(detected: .mccs, baseKey: "X-1-1", port: "dispext0",
                                       chosen: ["X-1-1": .gigabyte]) == .mccs)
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
}
