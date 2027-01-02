internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let unroutable = [
    deathAdder(interface: nil), deathAdder(interface: 1), modelO(interface: nil), modelO(interface: 1), modelO(interface: 3), aerox(interface: nil), aerox(interface: 0), aerox(interface: 2),
    aerox(interface: 4), highRate(0xD028), highRate(0xD050, input: 36), highRate(0xD048, interface: nil), highRate(0xD048, interface: 3), highRate(0xD049, interface: nil),
    highRate(0xD049, interface: 3), device(0x3434, 0xD033, usage: (0x008C, 1), input: [0x54: 3])
]

private func unnumbered(_ text: String) -> HIDReport { HIDReport(type: .feature, id: nil, payload: wire(text)) }

// --- [RAZER]

private let setter = Exchange(setting: "00 3F 00 00 00 07 04 05 01 03 20 04 B0 @88 90 00")
private let earlierAxes = axes("02 3F 00 00 00 07 04 85 00 01 90 03 E8 @88 FC 00")
private let freshAxes = axes("02 3F 00 00 00 07 04 85 00 01 90 04 B0 @88 A3 00")
private let changedAxes = axes("02 3F 00 00 00 07 04 85 00 03 20 04 B0 @88 11 00")
private let resolutionLimits: [(dpi: UInt16, word: String, written: String, read: String)] = [(100, "00 64", "D7", "56"), (20_000, "4E 20", "DD", "5C")]

private let malformedAxes = [
    "02 3F 00 00 00 04 04 85 00 01 90 04 @88 10 00", "02 3F 00 00 00 51 04 85 00 01 90 04 B0 @88 F5 00", "02 3F 00 01 00 07 04 85 00 01 90 04 B0 @88 A2 00",
    "02 3F 00 00 00 07 04 85 00 01 90 04 B0 @88 A2 00", "02 3E 00 00 00 07 04 85 00 01 90 04 B0 @88 A3 00"
]

private func deathAdder(interface: UInt8? = 0) -> HIDConnection.Descriptor { device(0x1532, 0x0084, input: [nil: 90], feature: [nil: 90], interface: interface, serial: "DA") }
private func axes(_ answer: String) -> [Exchange] { [Exchange(setting: "00 3F 00 00 00 07 04 85 @88 86 00"), Exchange(reply: answer)] }
private func setterReply(_ status: Int = 2) -> String { "0\(status) 3F 00 00 00 07 04 05 01 03 20 04 B0 @88 90 00" }

// --- [GLORIOUS]

private let wirelessLevels: [(status: String, level: String, percentage: UInt8?)] = [("A1", "00", 0), ("A1", "64", 100), ("A1", "65", nil), ("A4", "50", nil), ("A0", "15", nil), ("FE", "01", nil)]

private func modelO(_ productID: UInt32 = 0x2011, interface: UInt8? = 2) -> HIDConnection.Descriptor { device(0x258A, productID, feature: [nil: 64], interface: interface) }

// --- [SINOWEALTH]

private func activeProfile(_ slot: String, firmware: String = "32 36 34 32") -> [Exchange] { reading("05 01", "05 01 \(firmware)", notices: nil) + reading("05 02", "05 02 \(slot)", notices: nil) }

// --- [AEROX]

private let steps: [(raw: String, percentage: UInt8?, charging: Bool)] = [("84", 15, true), ("00", nil, false), ("80", nil, true), ("01", 0, false), ("15", 100, false), ("16", nil, false)]
private let submissions: [(productID: UInt32, rate: String, save: String)] = [(0x1838, "6B", "51"), (0x1878, "6B", "51"), (0x183A, "2B", "11"), (0x187A, "2B", "11")]

private func aerox(_ productID: UInt32 = 0x1838, interface: UInt8? = 3) -> HIDConnection.Descriptor {
    device(0x1038, productID, usage: (0xFFC0, 1), input: [nil: 4], output: [nil: 8], interface: interface)
}

// --- [KEYCHRON]

private let words = "90 01 20 03 40 06 80 0C 88 13"
private let (unlinked, relayed) = ("51 06 01 00 34 34 33 D0 22 01 01 53", "54 E4 00 | 54 E4 01")

private let buttons: [(action: Keychron.Button.Action, bytes: String)] = [
    (.factory, "00"), (.mouse(buttons: 8, vertical: 0, horizontal: 0), "01 08"), (.keyboard(modifiers: 2, key: 4), "02 02 04"), (.consumer(0xE2), "03 E2"), (.dpi(2), "05 02"),
    (.lighting(0x11), "06 11"), (.shortcut(page: 7, payload: Data([8, 6, 0, 0, 0])), "08 07 08 06"), (.disabled, "09")
]

private let changedPresets: [(live: String, error: DeviceError)] = [
    (preset(count: "00"), .unsupportedReport), (preset(count: "06"), .unsupportedReport), (preset("43 44 44"), .conflict), (preset("44 44 40"), .conflict),
    (preset(words: "90 01 20 03 41 06 80 0C 88 13"), .conflict), (preset(profile: "01"), .staleTarget)
]

private func classic(_ productID: UInt32 = 0xD030) -> HIDConnection.Descriptor {
    device(0x3434, productID, usage: (0x008C, 1), input: [0x54: 3], feature: [0x51: 21, 0x52: 65, 0x53: 1_001], interface: 3, serial: "M3")
}

private func highRate(_ productID: UInt32 = 0xD050, input: Int = 64, interface: UInt8? = 4) -> HIDConnection.Descriptor {
    device(0x3434, productID, usage: (0xFF0A, 1), input: [0xB4: input, 0xB6: 21], output: [0xB3: 64, 0xB5: 21], interface: interface, serial: "8K")
}

private func reading(_ request: String, _ answer: String, notices: String? = "54 E4 00") -> [Exchange] {
    [.init(setting: request, notices: notices), .init(reading: wire(request).first, reply: answer)]
}

private func rate(_ selections: String, notices: String? = "54 E4 00") -> [Exchange] { reading("51 07", "51 07 00 \(selections) \(words) 35 00 08", notices: notices) }
private func link(_ status: String = "51 06 01 00 34 34 33 D0 22 01 09 57") -> [Exchange] { reading("51 03", "51 03 01 34 34 33 D0 01") + reading("51 06", status) }

private func preset(_ selections: String = "44 44 44", profile: String = "00", words: String = words, count: String = "05", flags: String = "35", debounce: String = "08") -> String {
    "52 67 \(profile) \(selections) \(words) \(count) \(flags) \(debounce)"
}

private func presets(_ answer: String = preset()) -> [Exchange] { link() + reading("52 67", answer, notices: relayed) }

private func button(_ type: String, _ detail: String? = nil) -> [Exchange] {
    let table = reading("52 67", preset(), notices: nil) + reading("52 61", "52 61 00 00 00 00 \(type)", notices: nil)
    return table + (detail.map { detail in reading("52 62 04", "52 62 04 00 \(detail)", notices: nil) } ?? [])
}

private func stages(_ stage: String, third: String = "40 06", status: String = "00") -> Exchange { "B3 06 > B4 06 \(status) 00 \(stage) 00 90 01 20 03 \(third) 80 0C 88 13 @31 01 03 05 07 09 0B" }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct VendorReportTests {
    @Test(arguments: unroutable) func noProtocolClaimsADeviceWithoutItsOwnEvidence(descriptor: HIDConnection.Descriptor) async throws {
        try await Conversation(with: descriptor).open { connection in
            #expect(throws: DeviceError.unsupportedRoute) { try Razer(connection) }
            #expect(throws: DeviceError.unsupportedRoute) { try GloriousWireless(connection) }
            #expect(throws: DeviceError.unsupportedRoute) { try Sinowealth(connection) }
            #expect(throws: DeviceError.unsupportedRoute) { try SteelSeries(connection) }
            #expect(throws: DeviceError.unsupportedRoute) { try Keychron(connection) }
        }
    }

    // --- [RAZER]

    @Test(arguments: 1...5) func anEditOfOneAxisWritesTheFreshOtherAxisOnceAndRereadsBoth(status: Int) async throws {
        let isAccepted = status == 2
        let conversation = Conversation(with: deathAdder(), earlierAxes, freshAxes, [setter, Exchange(reply: setterReply(status))], isAccepted ? changedAxes : freshAxes)
        try await conversation.open { connection in
            let mouse = try Razer(connection)
            let before = try await mouse.dpi(until: deadline)
            #expect([before.x, before.y] == [400, 1_000])
            let attempt = try #require(try await mouse.setDPI(.init(x: 800), expecting: before, until: deadline).attempt)
            let (reply, now) = (unnumbered(setterReply(status)), try attempt.readback.get())
            #expect(attempt.stopped == (isAccepted ? nil : .refused(reply)))
            #expect(attempt.writes.map(\.acknowledgment) == [isAccepted ? .success(reply) : .failure(.refused(reply))])
            #expect(attempt.writes.map(\.fields) as? [[Razer.Field]] == [[.horizontalDPI]])
            #expect([now.x, now.y] == [isAccepted ? 800 : 400, 1_200])
        }
        #expect(conversation.budgets == [0, 600, 600, 1_200, 1_200, 1_800, 1_800, 2_400].map { elapsed in .seconds(60) - .microseconds(elapsed) })
    }

    @Test(arguments: malformedAxes) func aFullWidthReplyStillNeedsBothAxesAndItsOwnHeader(answer: String) async throws {
        try await Conversation(with: deathAdder(), axes(answer)).open { connection in
            let error = await #expect(throws: DeviceError.self) { try await Razer(connection).dpi(until: deadline) }
            #expect(error?.stage == .unexpectedReply(unnumbered(answer)))
        }
    }

    @Test(arguments: [99, 20_001] as [UInt16]) func aResolutionOutsideTheSensorIsNeverSubmitted(dpi: UInt16) async throws {
        try await Conversation(with: deathAdder(), axes("02 3F 00 00 00 05 04 85 00 01 90 04 B0 @88 A1 00")).open { connection in
            let mouse = try Razer(connection)
            let current = try await mouse.dpi(until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.setDPI(.init(x: dpi), expecting: current, until: deadline) }
        }
    }

    @Test(arguments: resolutionLimits) func bothResolutionLimitsAreWritable(dpi: UInt16, word: String, written: String, read: String) async throws {
        let echo = "3F 00 00 00 07 04 05 01 \(word) 04 B0 @88 \(written) 00"
        let after = axes("02 3F 00 00 00 07 04 85 00 \(word) 04 B0 @88 \(read) 00")
        try await Conversation(with: deathAdder(), freshAxes, freshAxes, [Exchange(setting: "00 \(echo)"), Exchange(reply: "02 \(echo)")], after).open { connection in
            let mouse = try Razer(connection)
            let (_, now) = try await mouse.setDPI(.init(x: dpi), expecting: mouse.dpi(until: deadline), until: deadline).confirmed([Razer.Field.horizontalDPI])
            #expect([now.x, now.y] == [dpi, 1_200])
        }
    }

    @Test func aControlReplyCannotBeRequestedOnTheInterruptRoute() async throws {
        try await Conversation(with: deathAdder()).open { connection in
            let query = unnumbered("00 3F 00 00 00 07 04 85 @88 86 00")
            let answer = HIDReport.Reply(.response, id: nil, length: 90, offset: 0, bytes: wire("02 3F"), mask: wire("FF FF"))
            await #expect(throws: DeviceError.unsupportedRoute) { try await connection.exchange(query, matching: [answer], until: deadline) }
        }
    }

    @Test func anUnansweredSetterBlocksItsRepeatAcrossReopeningUntilItsOwnControlReply() async throws {
        let fixture = DeviceFixture()
        try await Conversation(with: deathAdder(), earlierAxes, freshAxes, [setter.then { _, _ in fixture.clock.advance(by: .microseconds(100)) }], on: fixture).open { connection in
            let mouse = try Razer(connection)
            let prior = try await mouse.dpi(until: deadline)
            let edit = try await mouse.setDPI(.init(x: 800), expecting: prior, until: fixture.clock.now + .milliseconds(1))
            let attempt = try #require(edit.attempt)
            #expect(attempt.stopped == .deadline)
            #expect(attempt.writes.map(\.acknowledgment) == [.failure(.deadline)])
            #expect(try attempt.writes.first?.submission.get().operation == .edit)
            #expect(attempt.readback.failure == .deadline)
        }
        let retried = Array(freshAxes.suffix(1)) + freshAxes + [setter, Exchange(reply: setterReply())] + changedAxes
        try await Conversation(with: deathAdder(), earlierAxes, freshAxes, axes(setterReply()), retried, on: fixture).open { connection in
            let mouse = try Razer(connection)
            let prior = try await mouse.dpi(until: deadline)
            connection.deliver(setterReply())
            await #expect(throws: DeviceError.ambiguousReply) { try await mouse.setDPI(.init(x: 800), expecting: prior, until: deadline) }
            let error = await #expect(throws: DeviceError.self) { try await mouse.dpi(until: deadline) }
            #expect(error?.stage == .unexpectedReply(unnumbered(setterReply())))
            _ = try await connection.report(.feature, id: nil, until: deadline)
            let (_, now) = try await mouse.setDPI(.init(x: 800), expecting: prior, until: deadline).confirmed([Razer.Field.horizontalDPI])
            #expect(now.x == 800)
        }
    }

    // --- [GLORIOUS]

    @Test func collectionsOpenTogetherKeepTheirOwnInterfaceEvidence() async throws {
        let fixture = DeviceFixture()
        try await Conversation(with: modelO(interface: 1), [Exchange(reply: "A1 00 00 00 00 83 00 46")], on: fixture).open { first in
            try await Conversation(with: modelO(), on: fixture).open(id: 42) { second in
                let mouse = try GloriousWireless(second)
                #expect(mouse.target == second.target)
                #expect(throws: DeviceError.unsupportedRoute) { try GloriousWireless(first) }
                let reading = try await first.report(.feature, id: nil, until: deadline)
                #expect(reading == unnumbered("A1 00 00 00 00 83 00 46 @64"))
            }
        }
    }

    @Test(arguments: wirelessLevels) func aWirelessChargeNeedsItsReportingStatus(status: String, level: String, percentage: UInt8?) async throws {
        let conversation = Conversation(with: modelO(), [Exchange(setting: "00 00 02 02 00 83"), Exchange(reply: "\(status) 00 00 00 00 83 00 \(level)")])
        try await conversation.open { connection in
            let battery = try await GloriousWireless(connection).battery(until: deadline)
            #expect(battery.percentage == percentage)
            #expect(battery.report == unnumbered("\(status) 00 00 00 00 83 00 \(level) @64"))
        }
        #expect(conversation.budgets == [.seconds(60), .milliseconds(59_950)])
    }

    @Test func aCollectionCanSpecifyItsOwnControlResponseDelay() async throws {
        let delay = Duration.milliseconds(18)
        let fixture = DeviceFixture(elapsing: [delay])
        let script = Conversation(with: modelO(), [Exchange(setting: "00 00 02 02 00 83"), Exchange(reply: "A1 00 00 00 00 83 00 32")], on: fixture)
        let battery = try await script.open(responseDelay: delay) { connection in try await GloriousWireless(connection).battery(until: deadline) }
        #expect(battery.percentage == 50)
        #expect(script.budgets == [.seconds(60), .seconds(60) - delay])
    }

    @Test func aWirelessChargeNeedsItsCommandEcho() async throws {
        try await Conversation(with: modelO(0x2022), [Exchange(setting: "00 00 02 02 00 83"), Exchange(reply: "A1 00 00 00 00 82 00 32")]).open { connection in
            let error = await #expect(throws: DeviceError.self) { try await GloriousWireless(connection).battery(until: deadline) }
            #expect(error?.stage == .unexpectedReply(unnumbered("A1 00 00 00 00 82 00 32 @64")))
        }
    }

    // --- [SINOWEALTH]

    @Test(arguments: [4, 6] as [UInt8]) func aTwoProfileFirmwareSelectsBySubmissionThenAsks(configuration: UInt8) async throws {
        let mouse = device(0x258A, 0x0051, usage: (1, 6), feature: [configuration: 64, 5: 6])
        try await Conversation(with: mouse, activeProfile("01"), activeProfile("01"), [Exchange(setting: "05 02 02")], activeProfile("02")).open { connection in
            let mouse = try Sinowealth(connection)
            let edit = try await mouse.selectProfile(2, expecting: mouse.activeProfile(until: deadline), until: deadline)
            let (prior, now) = try edit.confirmed([Sinowealth.Field.profile])
            #expect(prior.firmware == Data("2642".utf8))
            #expect([prior.slots, prior.slot, now.slot] == [2, 1, 2])
            #expect(edit.attempt?.writes.first?.acknowledgment == nil)
        }
    }

    @Test(arguments: [1, 2, 0xFF] as [UInt8]) func aOneProfileFirmwareKeepsItsReadingWithoutAuthorizingIt(slot: UInt8) async throws {
        let mouse = device(0x258A, 0x0036, usage: (1, 6), feature: [4: 64, 5: 6])
        try await Conversation(with: mouse, activeProfile([slot].hexEncodedString(), firmware: "56 31 30 33")).open { connection in
            let mouse = try Sinowealth(connection)
            let current = try await mouse.activeProfile(until: deadline)
            #expect([current.slots, current.slot] == [1, slot])
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.selectProfile(2, expecting: current, until: deadline) }
        }
    }

    @Test func aFirmwareReplyCannotSupplyTheActiveProfile() async throws {
        let script: [Exchange] = activeProfile("01").dropLast() + [Exchange(reading: 0x05, reply: "05 01 32 36 34 32")]
        try await Conversation(with: device(0x258A, 0x0051, usage: (1, 6), feature: [4: 64, 5: 6]), script).open { connection in
            let error = await #expect(throws: DeviceError.self) { try await Sinowealth(connection).activeProfile(until: deadline) }
            #expect(error?.stage == .unexpectedReply(report("05 01 32 36 34 32", .feature)))
        }
    }

    // --- [AEROX]

    @Test(arguments: steps) func aReceiverChargeNeedsItsEchoWithinItsOwnWindow(raw: String, percentage: UInt8?, charging: Bool) async throws {
        let conversation = Conversation(with: aerox(), ["D2 > 92 15 | D2 \(raw) AA BB"])
        try await conversation.open { connection in
            let battery = try await SteelSeries(connection).battery(until: deadline)
            #expect(battery.report.wireBytes == wire("D2 \(raw) AA BB"))
            #expect(battery.percentage == percentage)
            #expect(battery.isCharging == charging)
            #expect(battery.isAttributed)
        }
        #expect(conversation.budgets == [.milliseconds(200)])
    }

    @Test(arguments: [0x183A, 0x187A] as [UInt32]) func aCableSampleStaysUnattributedWithinTheCallersShorterWindow(productID: UInt32) async throws {
        let conversation = Conversation(with: aerox(productID), ["92 > 57 D2"])
        try await conversation.open { connection in
            let battery = try await SteelSeries(connection).battery(layout: .percentageAboveSteps, until: conversation.fixture.clock.now + .milliseconds(45))
            #expect(battery.percentage == 82)
            #expect(battery.isCharging)
            #expect(!battery.isAttributed)
        }
        #expect(conversation.budgets == [.milliseconds(45)])
    }

    @Test(arguments: submissions) func aRateIsSavedOnlyByItsOwnRequestAndLeavesUnknownInputVisible(productID: UInt32, rate: String, save: String) async throws {
        let conversation = Conversation(with: aerox(productID), ["\(rate) 01 > A0 AA BB CC", "\(save) 00"])
        try await conversation.open(observing: .init(capacity: 2, includesUnnumbered: true)) { connection in
            let (mouse, events) = (try SteelSeries(connection), try connection.events())
            let submission = try await mouse.setPollingRate(.hz500, until: deadline)
            #expect(submission.operation == .send)
            #expect(conversation.count == 1)
            _ = try await mouse.save(until: deadline)
            let event = try await events.first { _ in true }
            #expect(event?.packet == wire("A0 AA BB CC"))
            #expect(event?.notification == nil)
        }
    }

    @Test func ratesCountDownAndTheirUnknownRepliesBlockALaterCharge() async throws {
        try await Conversation(with: aerox(0x1878), ["6B 03", "6B 02", "6B 01", "6B 00"]).open { connection in
            let mouse = try SteelSeries(connection)
            try await [SteelSeries.PollingRate.hz125, .hz250, .hz500, .hz1000].async.forEach { rate in _ = try await mouse.setPollingRate(rate, until: deadline) }
            connection.deliver("D2 84")
            await #expect(throws: DeviceError.ambiguousReply) { try await mouse.battery(until: deadline) }
        }
    }

    // --- [KEYCHRON]

    @Test(arguments: [(0xD031, "54 E4 00", .hz1000), (0xD033, nil, .hz500)] as [(UInt32, String?, Keychron.PollingRate)]) func cableAndReceiverReadTheirOwnRateSelection(
        productID: UInt32, notices: String?, value: Keychron.PollingRate
    ) async throws {
        try await Conversation(with: classic(productID), rate("14 24 04", notices: notices)).open { connection in
            let rate = try await Keychron(connection).pollingRate(until: deadline)
            #expect(rate.value == value)
            #expect(rate.selections == [0x14, 0x24, 4])
        }
    }

    @Test func aQueuedRateIsReadBackWithoutAReadyNotice() async throws {
        let set = Exchange(setting: "51 41 01 01 01 7D 00 F4 01 E8 03", notices: "54 E4 00")
        try await Conversation(with: classic(), rate("24 24 24"), rate("24 24 24"), [set], rate("14 14 14")).open { connection in
            let receiver = try Keychron(connection)
            let edit = try await receiver.setPollingRate(.hz500, expecting: receiver.pollingRate(until: deadline), until: deadline)
            let (prior, now) = try edit.confirmed([Keychron.Field.pollingRate])
            #expect([prior.value, now.value] == [.hz1000, .hz500])
            #expect(edit.attempt?.writes.map(\.acknowledgment) == [.success(report("54 E4 00"))])
        }
    }

    @Test func aChangedSiblingSelectionStopsAnEquivalentRate() async throws {
        try await Conversation(with: classic(), rate("24 24 24"), rate("14 24 04")).open { connection in
            let receiver = try Keychron(connection)
            let prior = try await receiver.pollingRate(until: deadline)
            await #expect(throws: DeviceError.conflict) { try await receiver.setPollingRate(.hz500, expecting: prior, until: deadline) }
        }
    }

    @Test func aLostLinkEndsTheMouseEvenWhenTheSameProductReturns() async throws {
        try await Conversation(with: classic(), link(), presets(), link(unlinked), link()).open { connection in
            let (receiver, change) = (try Keychron(connection), Keychron.Sensor.Change(reversesScroll: true))
            let (charge, settings) = (try await receiver.battery(until: deadline), try await receiver.presets(until: deadline))
            #expect([charge.isLinked, charge.isCharging] == [true, false])
            #expect([charge.rawPercentage, charge.percentage] == [87, 87])
            #expect(charge.target == settings.target)
            let lost = try await receiver.battery(until: deadline)
            #expect([lost.isLinked, lost.isCharging] == [false, nil])
            #expect([lost.rawPercentage, lost.percentage] == [83, nil])
            await #expect(throws: DeviceError.staleTarget) { try await receiver.setSensor(change, expecting: settings, until: deadline) }
            let mouse = try await receiver.connectedMouse(until: deadline)
            #expect([mouse.vendorID, mouse.productID] == [0x3434, 0xD033])
            #expect(try #require(mouse.target) != charge.target)
            await #expect(throws: DeviceError.staleTarget) { try await receiver.setSensor(change, expecting: settings, until: deadline) }
        }
    }

    @Test func aSensorEditKeepsEveryOtherLiveFlag() async throws {
        let set = Exchange(setting: "51 42 01 01 02 01 00 02", notices: "54 E4 00")
        try await Conversation(with: classic(), presets(), presets(), [set], presets(preset(flags: "75"))).open { connection in
            let receiver = try Keychron(connection)
            let edit = try await receiver.setSensor(.init(reversesScroll: true), expecting: receiver.presets(until: deadline), until: deadline)
            let (prior, now) = try edit.confirmed([Keychron.Field.sensor])
            #expect([prior.profile, prior.stage, prior.count, prior.debounce] == [0, 4, 5, 8])
            #expect(prior.values == [400, 800, 1_600, 3_200, 5_000])
            let (before, after) = (try #require(prior.sensor), try #require(now.sensor))
            #expect([before.liftHeight, after.liftHeight] == [1, 1])
            #expect([before.usesRippleControl, before.usesAngleCorrection, before.usesMotionSync, before.reversesScroll] == [true, false, true, false])
            #expect([after.usesRippleControl, after.usesAngleCorrection, after.usesMotionSync, after.reversesScroll] == [true, false, true, true])
        }
    }

    @Test(arguments: [0, 20] as [UInt8]) func aWiredDebounceTakesBothLimitsWithoutANotice(milliseconds: UInt8) async throws {
        let (value, before) = ([milliseconds].hexEncodedString(), reading("52 67", preset(), notices: nil))
        try await Conversation(with: classic(0xD033), before, before, [Exchange(setting: "51 43 \(value)")], reading("52 67", preset(debounce: value), notices: nil)).open { connection in
            let mouse = try Keychron(connection)
            let current = try await mouse.presets(until: deadline)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.setDebounce(21, expecting: current, until: deadline) }
            let (_, now) = try await mouse.setDebounce(milliseconds, expecting: current, until: deadline).confirmed([Keychron.Field.debounce])
            #expect(now.debounce == milliseconds)
        }
    }

    // --- [KEYCHRON_RELAY]

    @Test func aRelayedReadWaitsForReadyBeforeItsOneGET() async throws {
        let fixture = DeviceFixture()
        let (queued, remaining) = fixture.delaying(Exchange(setting: "52 67", notices: "54 E4 00"), by: .milliseconds(7))
        let conversation = Conversation(with: classic(), link(), [queued, Exchange(reading: 0x52, reply: preset())], on: fixture)
        try await conversation.open { connection in
            let receiver = try Keychron(connection)
            let work = Task { try await receiver.presets(until: deadline) }
            try await fixture.reached(remaining)
            #expect(conversation.count == 5)
            connection.deliver("54 E4 01")
            #expect(try await work.value.stage == 4)
        }
    }

    @Test func aReadCancelledBeforeReadyBlocksTheNextRelayAlone() async throws {
        let fixture = DeviceFixture()
        let (queued, remaining) = fixture.delaying(Exchange(setting: "52 67", notices: "54 E4 00"), by: .milliseconds(7))
        try await Conversation(with: classic(), link(), [queued], link(), rate("24 24 24"), on: fixture).open { connection in
            let receiver = try Keychron(connection)
            let work = Task { try await receiver.presets(until: deadline) }
            try await fixture.reached(remaining)
            work.cancel()
            let error = await #expect(throws: DeviceError.self) { try await work.value }
            #expect(error?.stage == .cancelled)
            await #expect(throws: DeviceError.ambiguousReply) { try await receiver.presets(until: deadline) }
            connection.deliver("54 E4 01")
            #expect(try await receiver.pollingRate(until: deadline).value == .hz1000)
        }
    }

    @Test func aButtonTableCannotAnswerForTheLiveProfile() async throws {
        try await Conversation(with: classic(), presets("52 61 00 00 00 00 01")).open { connection in
            let error = await #expect(throws: DeviceError.self) { try await Keychron(connection).presets(until: deadline) }
            #expect(error?.stage == .unexpectedReply(report("52 61 00 00 00 00 01 @65", .feature)))
        }
    }

    // --- [KEYCHRON_PRESETS]

    @Test func aStageChangeWritesEveryLiveValueBack() async throws {
        let set = Exchange(setting: "51 40 02 02 02 \(words) 05", notices: "54 E4 00")
        try await Conversation(with: classic(), presets(), presets(), [set], presets(preset("42 42 42"))).open { connection in
            let receiver = try Keychron(connection)
            let (prior, now) = try await receiver.selectPreset(2, expecting: receiver.presets(until: deadline), until: deadline).confirmed([Keychron.Field.preset])
            #expect([prior.stage, now.stage] == [4, 2])
            #expect(now.selections == [0x42, 0x42, 0x42])
            #expect(now.values == [400, 800, 1_600, 3_200, 5_000])
        }
    }

    @Test(arguments: changedPresets) func aStageChangeNeedsTheWholeGroupItRead(live: String, error: DeviceError) async throws {
        try await Conversation(with: classic(), presets(), presets(live)).open { connection in
            let receiver = try Keychron(connection)
            let prior = try await receiver.presets(until: deadline)
            await #expect(throws: error) { try await receiver.selectPreset(2, expecting: prior, until: deadline) }
        }
    }

    @Test(arguments: [(0xD050, nil), (0xD028, .m3HighRate)] as [(UInt32, Keychron.Layout?)]) func aHighRateStageNeedsItsOwnReadingAfterAnUnconfirmedNotice(
        productID: UInt32, layout: Keychron.Layout?
    ) async throws {
        let set: Exchange = "B5 40 02 02 02 \(words) 05 > B6 40 00 02"
        try await Conversation(with: highRate(productID), [stages("04"), stages("04"), set, stages("02", third: "41 06")]).open { connection in
            let mouse = try Keychron(connection, layout: layout)
            let edit = try await mouse.selectPreset(2, expecting: mouse.presets(until: deadline), until: deadline)
            let (prior, now) = try edit.confirmed([Keychron.Field.preset])
            #expect([prior.stage, now.stage] == [4, 2])
            #expect(prior.enabledFlags == [1, 3, 5, 7, 9, 11])
            #expect(prior.sensor == nil)
            #expect(now.values == [400, 800, 1_601, 3_200, 5_000])
            #expect(edit.attempt?.writes.first?.acknowledgment == nil)
        }
    }

    @Test func aNonzeroHighRateStatusYieldsNoPresets() async throws {
        try await Conversation(with: highRate(), [stages("04", status: "02")]).open { connection in
            let refused = report("B4 06 02 00 04 00 \(words) @31 01 03 05 07 09 0B @64")
            await #expect(throws: DeviceError.refused(refused)) { try await Keychron(connection).presets(until: deadline) }
        }
    }

    // --- [KEYCHRON_IDENTITY]

    @Test(arguments: [0, 100, 101, 255] as [UInt8], [Keychron.Layout.m5Battery, .m6Battery]) func aBatteryLayoutReadsItsPercentageAlone(level: UInt8, layout: Keychron.Layout) async throws {
        try await Conversation(with: highRate(0xD028, input: 21), ["B3 06 > B4 06 @20 \([level].hexEncodedString())"]).open { connection in
            let mouse = try Keychron(connection, layout: layout)
            let battery = try await mouse.battery(until: deadline)
            #expect([battery.rawPercentage, battery.percentage] == [level, level > 100 ? nil : level])
            #expect([battery.isCharging, battery.isLinked] == [nil, nil])
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.presets(until: deadline) }
        }
    }

    @Test(arguments: [0xD038, 0xD043] as [UInt32]) func anUnidentifiedReceiverOffersItsIdentityAlone(productID: UInt32) async throws {
        try await Conversation(with: highRate(productID)).open { connection in
            let receiver = try Keychron(connection)
            #expect(receiver.isReceiver)
            #expect(receiver.productID == productID)
            #expect(receiver.layout == .unidentified)
            await #expect(throws: DeviceError.unsupportedRoute) { try await receiver.battery(until: deadline) }
            await #expect(throws: DeviceError.unsupportedRoute) { try await receiver.presets(until: deadline) }
        }
    }

    @Test func firmwareComesFromItsOwnComponentWithinItsDeclaredLength() async throws {
        let versions = reading("51 04 00", "51 04 07 31 2E 32 2E 32 72") + reading("51 04 AA", "51 04 06 63 2E 33 2E 30") + reading("51 04 AA", "51 04 13")
        try await Conversation(with: classic(), link(), versions).open { connection in
            let receiver = try Keychron(connection)
            #expect(try await receiver.firmware(of: .mouse, until: deadline) == "1.2.2r\0")
            #expect(try await receiver.firmware(of: .receiver, until: deadline) == "c.3.0\0")
            await #expect(throws: DeviceError.malformed(wire("51 04 13 @21"), offset: 2)) { try await receiver.firmware(of: .receiver, until: deadline) }
        }
    }

    // --- [KEYCHRON_BUTTONS]

    @Test(arguments: buttons) func aFunctionReplacesAnUnreadableMacroAndIsReadBack(action: Keychron.Button.Action, bytes: String) async throws {
        let set = Exchange(setting: "52 52 04 00 \(bytes)")
        try await Conversation(with: classic(0xD033), button("04"), button("04"), [set], button(String(bytes.prefix(2)), action == .factory ? nil : bytes)).open { connection in
            let mouse = try Keychron(connection)
            let (prior, now) = try await mouse.setButton(action, expecting: mouse.button(at: 4, until: deadline), until: deadline).confirmed([Keychron.Field.button(4)])
            #expect([prior.action, now.action] == [.macro, action])
        }
    }

    @Test func signedWheelDeltasAndUnknownFunctionsStayReadable() async throws {
        try await Conversation(with: classic(0xD033), button("01", "01 02 FE 7F"), button("E0", "E0 01 02 03 04 05 06")).open { connection in
            let mouse = try Keychron(connection)
            let (wheel, unknown) = (try await mouse.button(at: 4, until: deadline), try await mouse.button(at: 4, until: deadline))
            #expect(wheel.action == .mouse(buttons: 2, vertical: -2, horizontal: 127))
            #expect(unknown.action == .unknown(type: 0xE0, payload: wire("01 02 03 04 05 06")))
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.setButton(unknown.action, expecting: wheel, until: deadline) }
        }
    }

    @Test func theThousandByteFeatureStaysRawAndTheResetKeepsItsOwnLength() async throws {
        let (raw, reset) = ("53 53 01 @1000 F1", report("51 0B @64", .feature))
        try await Conversation(with: classic(0xD033), [Exchange(reading: 0x53, reply: raw), Exchange(setting: raw)]).open { connection in
            let read = try await connection.report(.feature, id: HIDReportID(rawValue: 0x53), until: deadline)
            #expect(read == report(raw, .feature))
            #expect(try await connection.send(read, until: deadline).report == read)
            await #expect(throws: DeviceError.malformed(reset.wireBytes, offset: 21)) { try await connection.send(reset, until: deadline) }
        }
    }
}
