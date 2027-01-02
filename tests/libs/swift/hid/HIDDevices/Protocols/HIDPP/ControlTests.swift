internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let lateralControl = "00 C3 00 A9 31 01 01 81 01"

private func listed(_ controls: String...) -> [Exchange] {
    let rows = controls.enumerated().map { index, control in Exchange("11 FF 09 1t 0\(index) > 11 FF 09 1t \(control)") }
    return ["11 FF 09 0t > 11 FF 09 0t 0\(controls.count)"] + rows
}

private func reading(_ state: String, of control: String = "C3") -> Exchange { "11 FF 09 2t 00 \(control) > 11 FF 09 2t 00 \(control) \(state)" }
private func setting(_ state: String) -> Exchange { "11 FF 09 3t 00 C3 \(state) > 11 FF 09 3t 00 C3 \(state)" }

private func controls(_ controls: [Exchange] = listed(lateralControl), version: String = "05") -> [Exchange] { directMouse + [feature("1B 04", at: "09", version: version)] + controls }

private func everyReporting(of mouse: HIDPP.Device) async throws -> [Result<HIDPP.Reporting, DeviceError>] {
    try await Array(
        mouse.read(HIDPP.controls, until: deadline).async.map { control -> Result<HIDPP.Reporting, DeviceError> in .success(try await mouse.read(HIDPP.reporting(for: control.get()), until: deadline))
        })
}

private func reporting(of mouse: HIDPP.Device) async throws -> HIDPP.Reporting { try #require(try await everyReporting(of: mouse).first).get() }

// --- [SETTINGS]

private let unadvertised: [HIDPP.Reporting.Change] = [.init(settings: [.persistent: true]), .init(settings: [.forcedXY: true]), .init(settings: [.analytics: true]), .init(settings: [.rawWheel: true])]
private let remapGroups: [(group: Int, isAllowed: Bool)] = [(0, false), (1, true), (2, false), (7, false), (8, true), (9, false)]

private struct Capabilities: Sendable {
    let version: String
    let group: UInt8?
    let additionalFlags: UInt8?
    let settings: [HIDPP.Reporting.Setting: Bool]
    let remap: HIDPP.Control.ID?
}

private struct ReportingEdit: Sendable {
    var control = lateralControl
    let before: String
    let change: HIDPP.Reporting.Change
    let request: String
    let after: String
    let fields: [HIDPP.Field]
    let settings: [HIDPP.Reporting.Setting: Bool]
    let remap: HIDPP.Control.ID?
}

private let capabilities = [
    Capabilities(version: "00", group: nil, additionalFlags: nil, settings: [.diverted: true], remap: nil),
    Capabilities(version: "01", group: 1, additionalFlags: nil, settings: [.diverted: true], remap: .middleButton),
    Capabilities(version: "02", group: 1, additionalFlags: 1, settings: [.diverted: true, .rawXY: true], remap: .middleButton)
]

private let edits = [
    ReportingEdit(
        before: "00", change: .init(settings: [.diverted: true, .rawXY: true]), request: "33", after: "11", fields: [.control(.gestureButton, .diverted), .control(.gestureButton, .rawXY)],
        settings: [.diverted: true, .rawXY: true], remap: nil),
    ReportingEdit(
        before: "11 00 52", change: .init(settings: [.diverted: false, .rawXY: false]), request: "22", after: "00 00 52",
        fields: [.control(.gestureButton, .diverted), .control(.gestureButton, .rawXY)], settings: [.diverted: false, .rawXY: false], remap: .middleButton),
    ReportingEdit(
        control: "00 C3 00 A9 71 01 01 01 0F", before: "00", change: .init(settings: [.persistent: true, .forcedXY: true, .analytics: true, .rawWheel: true]), request: "CC 00 00 0F",
        after: "44 00 00 05", fields: [.control(.gestureButton, .persistent), .control(.gestureButton, .forcedXY), .control(.gestureButton, .analytics), .control(.gestureButton, .rawWheel)],
        settings: [.diverted: false, .persistent: true, .rawXY: false, .forcedXY: true, .analytics: true, .rawWheel: true], remap: nil),
    ReportingEdit(before: "00 00 C4", change: .init(remap: .original), request: "00 00 C3", after: "00", fields: [.remap(.gestureButton)], settings: [.diverted: false, .rawXY: false], remap: nil)
]

extension HIDPP.Reporting { fileprivate var settings: [Setting: Bool] { Dictionary(uniqueKeysWithValues: Setting.allCases.compactMap { setting in self[setting].map { isOn in (setting, isOn) } }) } }

// --- [RESET]

private let bothControls = listed(lateralControl, "00 52 00 03 31 02 01 81 00")
private let bothDiverted = [reading("01"), reading("01", of: "52")]

private let refusedResets: [(version: String, expected: Int, script: [Exchange], error: DeviceError)] = [
    ("05", 2, bothDiverted, .unsupportedReport), ("06", 2, bothDiverted + [resetCapability("00")], .unsupportedReport), ("06", 2, bothDiverted + [resetCapability("02")], .unsupportedReport),
    ("06", 1, [reading("01"), resetCapability("01")] + bothControls, .conflict), ("06", 2, [reading("01"), reading("00", of: "52"), resetCapability("01")] + bothControls, .conflict)
]

private func resetCapability(_ flags: String) -> Exchange { "11 FF 09 4t > 11 FF 09 4t \(flags)" }

// --- [SCOPES]

private let installation = [reading("00"), setting("03"), reading("01")]
private let restoration = [reading("01"), setting("02"), reading("00")]
private let refusedSetting: Exchange = "11 FF 09 3t 00 C3 02 > 11 FF FF 09 3t 07"
private let settingRefusal = DeviceError.refused(report("11 FF FF 09 31 07 @20"))

private let refusedScopes: [(change: HIDPP.Reporting.Change, script: [Exchange], error: DeviceError)] = [
    (.init(), [], .unsupportedReport), (.init(settings: [.persistent: true]), [], .unsupportedReport), (.init(remap: .original), [], .unsupportedReport),
    (.init(settings: [.diverted: true]), [reading("00")], .unsupportedRoute)
]

private let releases: [(before: String, script: [Exchange], error: DeviceError?)] = [
    ("01", [reading("01")], .busy), ("00", installation + restoration, nil), ("00", installation + [reading("01 00 52"), setting("02"), reading("00 00 52")], nil),
    ("00", installation + [reading("00 00 52")], .conflict), ("00", installation + [reading("01"), setting("02"), reading("01")], .conflict),
    ("00", installation + [reading("01"), refusedSetting], settingRefusal)
]

private let sharedDeadlines: [(elapsed: Duration, remaining: [Exchange], errors: [DeviceError])] = [
    (.milliseconds(40), restoration, [.coreHID(.timeout)]), (.milliseconds(100), [], [.coreHID(.timeout), .deadline])
]

private func thumbwheel(_ mode: String, tag: String = "0t") -> [Exchange] { ["11 FF 10 \(tag) > 11 FF 10 \(tag) 00 12 00 78 00 0F 03 E8", "11 FF 10 1t > 11 FF 10 1t \(mode)"] }

private func pressed(in events: [HIDConnection.Event]) -> [(ordinal: UInt64, ids: [HIDPP.Control.ID])] {
    events.compactMap { event in if case .pressed(let ids)? = event.notification?.kind { (event.ordinal, ids) } else { nil } }
}

extension HIDPP.Device {
    fileprivate func divert(
        from prior: HIDPP.Reporting, _ change: HIDPP.Reporting.Change = .init(settings: [.diverted: true]), within interval: Duration = .seconds(2), holding body: Hold
    ) -> Task<UInt64, any Error> {
        Task {
            try await withReporting([.control(change, expecting: prior)], until: deadline, restorationTimeout: interval) { boundary async throws(DeviceError) in
                try await body.wait()
                return boundary
            }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ControlTests {

    // --- [SETTINGS]

    @Test(arguments: capabilities) private func eachVersionReadsOnlyTheFieldsItAdded(row: Capabilities) async throws {
        try await Conversation(with: bluetoothMouse, controls(version: row.version), [reading("11 00 52")]).mouse { mouse in
            let state = try await reporting(of: mouse)
            let control = state.control
            #expect(control.id == .gestureButton)
            #expect(control.task == 0x00A9)
            #expect([UInt16(control.index), control.flags.rawValue, UInt16(control.position)] == [0, UInt16(row.additionalFlags ?? 0) << 8 | 0x31, 1])
            #expect([control.group, control.mask] == [row.group, row.group.map { _ in 0x81 }])
            #expect(!control.isVirtual)
            #expect(state.settings == row.settings)
            #expect(state.remappedTo == row.remap)
        }
    }

    @Test(arguments: edits) private func anEditSetsTheValidityPairsOfItsOwnFieldsAlone(edit: ReportingEdit) async throws {
        let script = [reading(edit.before), reading(edit.before), "11 FF 09 3t 00 C3 \(edit.request) > 11 FF 09 3t 00 C3 \(edit.request)", reading(edit.after)]
        try await Conversation(with: bluetoothMouse, controls(listed(edit.control)), script).mouse { mouse in
            let (_, now) = try await mouse.write(HIDPP.controlReporting, edit.change, expecting: reporting(of: mouse), until: deadline).confirmed(edit.fields)
            #expect(now.settings == edit.settings)
            #expect(now.remappedTo == edit.remap)
        }
    }

    @Test(arguments: unadvertised) func aSettingTheControlLeavesOutIsNeverSubmitted(change: HIDPP.Reporting.Change) async throws {
        try await Conversation(with: bluetoothMouse, controls(), [reading("00"), reading("00")]).mouse { mouse in
            let prior = try await reporting(of: mouse)
            await #expect(throws: DeviceError.unsupportedReport) { try await mouse.write(HIDPP.controlReporting, change, expecting: prior, until: deadline) }
        }
    }

    @Test(arguments: remapGroups) func aRemapNeedsADestinationInOneOfTheSourceGroups(group: Int, isAllowed: Bool) async throws {
        let accepted = isAllowed ? [setting("00 00 C4"), reading("00 00 C4")] : []
        try await Conversation(with: bluetoothMouse, controls(listed(lateralControl, "00 C4 00 AA 80 02 0\(group)")), [reading("00"), reading("00")], accepted).mouse { mouse in
            let rows = try await mouse.read(HIDPP.controls, until: deadline)
            try #require(rows.count == 2)
            let destination = try rows[1].get()
            #expect(destination.isVirtual)
            let prior = try await mouse.read(HIDPP.reporting(for: rows[0].get()), until: deadline)
            let remapped = await Result { () async throws(DeviceError) in
                try await mouse.write(HIDPP.controlReporting, .init(remap: .control(destination)), expecting: prior, until: deadline).attempt?.readback.get().remappedTo
            }
            #expect(remapped == (isAllowed ? .success(.wheelModeButton) : .failure(.unsupportedReport)))
        }
    }

    @Test func anIncompleteEchoStopsTheEditBesideWhatTheDeviceNowHolds() async throws {
        let script = [reading("00"), reading("00"), "11 FF 09 3t 00 C3 33 > 11 FF 09 3t 00 C3 03", reading("01")]
        try await Conversation(with: bluetoothMouse, controls(), script).mouse { mouse in
            let edit = try await mouse.write(HIDPP.controlReporting, .init(settings: [.diverted: true, .rawXY: true]), expecting: reporting(of: mouse), until: deadline)
            let attempt = try #require(edit.attempt)
            let echo = report("11 FF 09 31 00 C3 03 @20")
            #expect(attempt.stopped == .unexpectedReply(echo))
            #expect(attempt.writes.map(\.acknowledgment) == [.success(echo)])
            #expect(try attempt.readback.get().settings == [.diverted: true, .rawXY: false])
        }
    }

    // --- [RESET]

    @Test(arguments: refusedResets) func aResetNeedsItsCapabilityAndEveryRowUnchanged(version: String, expected: Int, script: [Exchange], error: DeviceError) async throws {
        try await Conversation(with: bluetoothMouse, controls(bothControls, version: version), bothDiverted, script).mouse { mouse in
            let states = try await everyReporting(of: mouse)
            await #expect(throws: error) { try await mouse.resetReporting(expecting: Array(states.prefix(expected)), until: deadline) }
        }
    }

    @Test func oneResetKeepsEachRowsOwnReadback() async throws {
        let reset: [Exchange] = ["11 FF 09 5t > 11 FF 09 5t", "11 FF 09 2t 00 C3 > 11 FF FF 09 2t 07", reading("00", of: "52")]
        try await Conversation(with: bluetoothMouse, controls(bothControls, version: "06"), bothDiverted, bothDiverted, [resetCapability("01")], bothControls, reset).mouse { mouse in
            let edit = try await mouse.resetReporting(expecting: everyReporting(of: mouse), until: deadline)
            let fields: [HIDPP.Field] = [.control(.gestureButton, .diverted), .control(.gestureButton, .rawXY), .remap(.gestureButton), .control(.middleButton, .diverted), .remap(.middleButton)]
            let (prior, now) = try edit.confirmed(fields)
            #expect(prior.map { row in row.map { $0[.diverted] == true } } == [.success(true), .success(true)])
            #expect(now.map { row in row.mapError(\.stage).map { $0[.diverted] == true } } == [.failure(.refused(report("11 FF FF 09 21 07 @20"))), .success(false)])
        }
    }

    // --- [NOTIFICATIONS]

    @Test func eachDivertedOccurrenceDecodesItsOwnLayout() async throws {
        let packets = ["11 FF 09 00 00 C3 00 52 00 C4 01 0A", "11 FF 09 10 FF FE 00 03", "11 FF 09 20 00 C3 01 00 52 02 00 C4 03 01 0A 04 01 0B 05", "11 FF 09 40 1F FF FE", "11 FF 09 00"]
        try await Conversation(with: bluetoothMouse, controls()).mouse(observing: allReports) { mouse in
            _ = try await mouse.read(HIDPP.controls, until: deadline)
            packets.forEach { packet in mouse.connection.deliver(packet) }
            let events = try await Array(mouse.connection.events().prefix(10)).compactMap(\.notification)
            #expect(events.map(\.target) == Array(repeating: mouse.target, count: 5))
            try #require(events.count == 5)
            switch (events[0].kind, events[1].kind, events[2].kind, events[3].kind, events[4].kind) {
            case (.pressed(let ids), .xy(let x, let y), .analytics(let samples), .rawWheel(let wheel), .pressed(let released)):
                #expect(ids == [0xC3, 0x52, 0xC4, 0x010A])
                #expect([x, y] == [-2, 3])
                #expect(samples.map(\.id) == [0xC3, 0x52, 0xC4, 0x010A, 0x010B])
                #expect(samples.map(\.code) == [1, 2, 3, 4, 5])
                #expect(wheel.vertical == -2)
                #expect(wheel.periods == .atLeast(15))
                #expect(wheel.highResolution)
                #expect(released == [])
            default: Issue.record("Expected a press, signed XY, analytics, a raw wheel and a release, received \(events.map(\.kind))")
            }
        }
    }

    // --- [INSTALLATION]

    @Test func aHeldPressBelongsToSetupAndOnlyTheLastScopeRestores() async throws {
        let (held, first, second) = (Deferred<HIDConnection.Receipt, Never>(), Hold(), Hold())
        defer { [first, second].forEach { hold in hold.release.resolve() } }
        let install = [reading("00"), reading("00"), setting("33"), reading("11").then { connection, _ in held.resolve(connection.beginReceipt()) }]
        let restore = [reading("11"), setting("20"), reading("01")] + restoration
        let conversation = Conversation(with: bluetoothMouse, controls(), install, [reading("11")], restore)
        try await conversation.mouse(observing: allReports) { mouse in
            let (events, change) = (try mouse.connection.events(), HIDPP.Reporting.Change(settings: [.diverted: true, .rawXY: true]))
            let prior = try await reporting(of: mouse)
            let head = mouse.divert(from: prior, change, holding: first)
            try await first.entered.value()
            try await mouse.connection.deliver("11 FF 09 00 00 C3", receipt: held.value())
            mouse.connection.deliver("11 FF 09 00 00 C3 00 52")
            let joined = mouse.divert(from: prior, change, holding: second)
            try await second.entered.value()
            ["11 FF 09 00 00 52", "11 FF 09 00"].forEach { packet in mouse.connection.deliver(packet) }
            let count = conversation.count
            first.release.resolve()
            #expect(try await head.value == 10)
            #expect(conversation.count == count)
            second.release.resolve()
            #expect(try await joined.value == 12)
            let presses = pressed(in: try await Array(events.prefix(14)))
            #expect(presses.map(\.ordinal) == [10, 11, 13, 14])
            #expect(presses.map(\.ids) == [[0xC3], [0xC3, 0x52], [0x52], []])
        }
    }

    @Test(arguments: refusedScopes) func aScopeTakesReversibleReportingWithAReaderAlone(change: HIDPP.Reporting.Change, script: [Exchange], error: DeviceError) async throws {
        try await Conversation(with: bluetoothMouse, controls(), [reading("00")], script).mouse(observing: allReports) { mouse in
            let prior = try await reporting(of: mouse)
            await #expect(throws: error) { try await mouse.withReporting([.control(change, expecting: prior)], until: deadline, restorationTimeout: .seconds(2)) { boundary in boundary } }
        }
    }

    @Test func anActiveClaimRefusesEveryOtherWriterOfItsControl() async throws {
        let inside = Array(repeating: reading("01"), count: 3)
        try await Conversation(with: bluetoothMouse, controls(), [reading("00")], installation, inside, restoration).mouse(observing: allReports) { mouse in
            let events = try mouse.connection.events()
            let (prior, held) = (try await reporting(of: mouse), Hold())
            defer { held.release.resolve() }
            let scope = mouse.divert(from: prior, holding: held)
            try await held.entered.value()
            let live = try await mouse.read(HIDPP.reporting(for: prior.control), until: deadline)
            await #expect(throws: DeviceError.busy) {
                try await mouse.withReporting([.control(.init(settings: [.diverted: false]), expecting: live)], until: deadline, restorationTimeout: .seconds(2)) { boundary in boundary }
            }
            await #expect(throws: DeviceError.busy) { try await mouse.write(HIDPP.controlReporting, .init(settings: [.diverted: false]), expecting: live, until: deadline) }
            await #expect(throws: DeviceError.busy) { try await mouse.connection.send(report("11 FF 09 35 00 C3 02 @20", .output), to: mouse.target, until: deadline) }
            held.release.resolve()
            _ = try await scope.value
            extendLifetime(events)
        }
    }

    @Test func cancellingSetupBeforeItsReadbackRestoresThePossibleChangeAlone() async throws {
        let (fixture, body) = (DeviceFixture(), Hold())
        defer { body.release.resolve() }
        let (unanswered, remaining) = fixture.delaying("11 FF 09 31 00 C3 03", by: .milliseconds(7))
        let restore: [Exchange] = [reading("01 00 52"), "11 FF 09 32 00 C3 02 > 11 FF 09 32 00 C3 02", reading("00 00 52")]
        let conversation = Conversation(with: bluetoothMouse, controls(), [reading("00"), reading("00"), unanswered], restore, on: fixture)
        try await conversation.mouse(observing: allReports) { mouse in
            let events = try mouse.connection.events()
            let scope = mouse.divert(from: try await reporting(of: mouse), holding: body)
            try await fixture.reached(remaining)
            scope.cancel()
            let error = await #expect(throws: DeviceError.self) { try await scope.value }
            #expect(error?.stage == .cancelled)
            #expect(!body.entered.isResolved)
            extendLifetime(events)
        }
        let budgets: [Duration] = Array(conversation.budgets.suffix(3))
        let restorations: [Duration] = Array(repeating: .seconds(2), count: 3)
        #expect(budgets == restorations)
    }

    @Test func fifteenLostEchoesRefuseAnInstallationThatCouldNotBeRestored() async throws {
        let setters = (1...15).map { tag in "11 FF 09 3\(String(tag, radix: 16)) 00 C3 03" }
        let lost = setters.map(Exchange.init(stringLiteral:))
        try await Conversation(with: bluetoothMouse, controls(), [reading("00")], lost, [reading("00")]).mouse(observing: allReports) { mouse in
            let events = try mouse.connection.events()
            let prior = try await reporting(of: mouse)
            try await setters.async.forEach { setter in _ = try await mouse.connection.send(report("\(setter) @20", .output), to: mouse.target, until: deadline) }
            await #expect(throws: DeviceError.ambiguousReply) {
                try await mouse.withReporting([.control(.init(settings: [.diverted: true]), expecting: prior)], until: deadline, restorationTimeout: .seconds(2)) { boundary in boundary }
            }
            extendLifetime(events)
        }
    }

    // --- [RELEASE]

    @Test(arguments: releases) func aReleaseRestoresOnlyTheChangeItStillOwns(before: String, script: [Exchange], error: DeviceError?) async throws {
        try await Conversation(with: bluetoothMouse, controls(), [reading(before)], script).mouse(observing: allReports) { mouse in
            let events = try mouse.connection.events()
            let prior = try await reporting(of: mouse)
            let boundary = await Result { () async throws(DeviceError) in
                try await mouse.withReporting([.control(.init(settings: [.diverted: true]), expecting: prior)], until: deadline, restorationTimeout: .seconds(2)) { boundary in boundary }
            }
            #expect(boundary.failure?.stage == error)
            extendLifetime(events)
        }
    }

    @Test(arguments: sharedDeadlines) func independentRestorationsShareOneDeadlineAndSkipAFailedComparison(elapsed: Duration, remaining: [Exchange], errors: [DeviceError]) async throws {
        let fixture = DeviceFixture()
        let expired = Exchange("11 FF 10 01").then { _, _ throws(DeviceError) in
            fixture.clock.advance(by: elapsed)
            throw .coreHID(.timeout)
        }
        let install = installation + thumbwheel("00") + ["11 FF 10 2t 01 > 11 FF 10 2t 01"] + thumbwheel("01")
        let conversation = Conversation(
            with: bluetoothMouse, controls(), [reading("00"), feature("21 50", at: "10")], thumbwheel("00"), install, [expired], remaining, thumbwheel("01", tag: "02"), on: fixture)
        try await conversation.mouse(observing: allReports) { mouse in
            let events = try mouse.connection.events()
            let changes = [
                HIDPP.Diversion.control(.init(settings: [.diverted: true]), expecting: try await reporting(of: mouse)),
                .thumbwheel(.init(diverted: true), expecting: try await mouse.read(HIDPP.thumbwheel, until: deadline))
            ]
            let error = try await #require(throws: DeviceError.self) { try await mouse.withReporting(changes, until: deadline, restorationTimeout: .milliseconds(100)) { boundary in boundary } }
            #expect((error[case: \.aggregate] ?? [error]).map(\.stage) == errors)
            let budgets = [Duration.milliseconds(100)] + remaining.map { _ in .milliseconds(100) - elapsed }
            #expect(Array(conversation.budgets.suffix(budgets.count)) == budgets)
            #expect(try await mouse.read(HIDPP.thumbwheel, until: deadline).diverted)
            extendLifetime(events)
        }
    }

    @Test(arguments: [true, false]) func aDroppedCursorAndTheScopeExitShareOneRestorationAndOneRefusal(cursorFirst: Bool) async throws {
        let (fixture, scope, comparison) = (DeviceFixture(), Hold(), Hold())
        defer { [scope, comparison].forEach { hold in hold.release.resolve() } }
        let held = reading("01").then { _, _ async throws(DeviceError) in try await comparison.wait() }
        let conversation = Conversation(with: bluetoothMouse, controls(), [reading("00")], installation, [held, refusedSetting], on: fixture)
        let error = try await #require(throws: DeviceError.self) {
            try await conversation.mouse(observing: allReports) { mouse in
                let events = try mouse.connection.events()
                let work = mouse.divert(from: try await reporting(of: mouse), within: .milliseconds(30), holding: scope)
                try await scope.entered.value()
                let endings: [@Sendable () async throws -> Void] = [{ _ = try await events.first { _ in true } }, { scope.release.resolve() }]
                try await endings[cursorFirst ? 0 : 1]()
                try await comparison.entered.value()
                try await endings[cursorFirst ? 1 : 0]()
                fixture.clock.advance(by: .milliseconds(9))
                comparison.release.resolve()
                _ = try await work.value
            }
        }
        let (write, cause) = try #require(error[case: \.transaction])
        #expect(cause == settingRefusal)
        #expect(try write.submission.get().operation == .restore)
        #expect(write.storage == .temporary)
        #expect(write.fields as? [HIDPP.Field] == [.control(.gestureButton, .diverted)])
        #expect(conversation.budgets.suffix(2) == [.milliseconds(30), .milliseconds(21)])
    }

    @Test func leavingTheConnectionTakesTheRefusalFromAnEscapedScope() async throws {
        let (scope, escaped) = (Hold(), Deferred<Task<UInt64, any Error>, Never>())
        defer { scope.release.resolve() }
        let error = try await #require(throws: DeviceError.self) {
            try await Conversation(with: bluetoothMouse, controls(), [reading("00")], installation, [reading("01"), refusedSetting]).mouse(observing: allReports) { mouse in
                let events = try mouse.connection.events()
                escaped.resolve(mouse.divert(from: try await reporting(of: mouse), holding: scope))
                try await scope.entered.value()
                extendLifetime(events)
                throw DeviceError.cancelled
            }
        }
        #expect(error[case: \.aggregate]?.map(\.stage) == [.cancelled, settingRefusal])
        scope.release.resolve()
        await #expect(throws: DeviceError.closed) { try await escaped.value().value }
    }

    // --- [INPUT]

    private func divert(
        _ mouse: HIDPP.Device, tracking motion: Set<HIDPP.Control.ID> = [], installed: Deferred<Void, Never>, until count: Int, delivering deliver: (HIDConnection) async throws -> Void
    ) async throws -> [HIDPP.Input.Action] {
        let (events, actions, reached) = (try mouse.connection.events(), Recorded<HIDPP.Input.Action>(), Deferred<Void, Never>())
        let following = Task {
            try await mouse.diverted(tracking: motion).forEach { input in
                actions.append(input.action)
                _ = actions.elements.count == count ? reached.resolve() : false
            }
        }
        try await installed.value()
        try await mouse.connection.transaction(to: mouse.target, until: deadline) { _ in () }
        try await deliver(mouse.connection)
        try await reached.value()
        following.cancel()
        await #expect(throws: DeviceError.cancelled) { try await following.value }
        extendLifetime(events)
        return actions.elements
    }

    @Test func aDivertedControlSkipsAnEarlierHoldAndCancelsALaterOneBeforeRestoring() async throws {
        let (installed, earlier) = (Deferred<Void, Never>(), Deferred<HIDConnection.Receipt, Never>())
        let confirmed = reading("01").then { connection, _ in
            earlier.resolve(connection.beginReceipt())
            installed.resolve()
        }
        try await Conversation(with: bluetoothMouse, controls(), [reading("00"), reading("00"), setting("03"), confirmed], restoration).mouse(observing: allReports) { mouse in
            let actions = try await divert(mouse, installed: installed, until: 3) { connection in
                try await connection.deliver("11 FF 09 00 00 C3", receipt: earlier.value())
                ["11 FF 09 00 00 C3", "11 FF 09 00", "11 FF 09 00 00 C3", "11 FF 09 00", "11 FF 09 00 00 C3"].forEach { packet in connection.deliver(packet) }
            }
            expectNoDifference(actions, [.pressed(.gestureButton), .released(.gestureButton), .pressed(.gestureButton), .cancelled(.gestureButton)])
        }
    }

    @Test func aTrackedControlReportsMotionOnlyWhileItIsHeld() async throws {
        let installed = Deferred<Void, Never>()
        let install = [reading("00"), reading("00"), setting("33"), reading("11").then { _, _ in installed.resolve() }]
        try await Conversation(with: bluetoothMouse, controls(), install, [reading("11"), setting("20"), reading("01")], restoration).mouse(observing: allReports) { mouse in
            let actions = try await divert(mouse, tracking: [.gestureButton], installed: installed, until: 2) { connection in
                ["11 FF 09 10 00 01 00 01", "11 FF 09 00 00 C3 00 C3", "11 FF 09 10 FF FE 00 05"].forEach { packet in connection.deliver(packet) }
            }
            expectNoDifference(actions, [.pressed(.gestureButton), .moved([-2, 5]), .cancelled(.gestureButton)])
        }
    }

    @Test func anExplicitRequestNamesEveryUnavailableControl() async throws {
        let fixed = listed("00 C3 00 A9 11 01 01 81 00")
        try await Conversation(with: bluetoothMouse, controls(fixed)).mouse(observing: allReports) { mouse in
            let (events, refused) = (try mouse.connection.events(), Recorded<HIDPP.Input.Action>())
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.diverted([.gestureButton, .backButton]).forEach { input in refused.append(input.action) } }
            expectNoDifference(refused.elements, [.refused(.gestureButton, .unsupportedReport), .refused(.backButton, .unsupportedRoute)])
            extendLifetime(events)
        }
    }

    @Test func aControlAnotherWriterDivertedIsRefusedByName() async throws {
        try await Conversation(with: bluetoothMouse, controls(), [reading("01")]).mouse(observing: allReports) { mouse in
            let (events, refused) = (try mouse.connection.events(), Recorded<HIDPP.Input.Action>())
            await #expect(throws: DeviceError.unsupportedRoute) { try await mouse.diverted().forEach { input in refused.append(input.action) } }
            expectNoDifference(refused.elements, [.refused(.gestureButton, .busy)])
            extendLifetime(events)
        }
    }

    // --- [REPLACEMENT]

    @Test func aSlotReplacedDuringRestorationReceivesNoWrite() async throws {
        let table: [Exchange] = [
            "10 02 00 0t 1B 04 > 10 02 00 0t 09 00 05", "10 02 09 0t > 10 02 09 0t 01", "11 02 09 1t 00 > 11 02 09 1t \(lateralControl)", "10 02 09 2t 00 C3 > 11 02 09 2t 00 C3 00"
        ]
        let install: [Exchange] = ["10 02 09 2t 00 C3 > 11 02 09 2t 00 C3 00"] + confirmSecond + ["11 02 09 3t 00 C3 03 > 11 02 09 3t 00 C3 03", "10 02 09 2t 00 C3 > 11 02 09 2t 00 C3 01"]
        let replaced: Exchange = "10 02 09 2t 00 C3 > \(secondGone) | \(secondOnline) | 11 02 09 2t 00 C3 01"
        try await Conversation(with: unifying, unifyingSlots, reach(2), table, install, [replaced]).receiver(observing: allReports) { receiver in
            let events = try receiver.connection.events()
            let mouse = try await receiver.device(in: receiver.slots(until: deadline)[1], until: deadline)
            let prior = try await reporting(of: mouse)
            let error = await #expect(throws: DeviceError.self) {
                try await mouse.withReporting([.control(.init(settings: [.diverted: true]), expecting: prior)], until: deadline, restorationTimeout: .seconds(2)) { boundary in boundary }
            }
            #expect(error?.stage == .staleTarget)
            await receiver.connection.queue.drain()
            extendLifetime(events)
        }
    }
}
