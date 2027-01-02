internal import AsyncAlgorithms
internal import CDarwin.IOMessage
internal import CustomDump
internal import Encoding
internal import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class PowerManagement: Sendable {
    enum Event: Equatable, Sendable {
        case answered(SystemSleep.PowerChange.Answer, Int)
        case deregistered
        case destroyed
        case closed
    }

    let events: AsyncStream<Event>
    private let event: AsyncStream<Event>.Continuation
    private let context = Mutex<UInt>(0)
    private let connection: io_connect_t
    private let status: IOReturn

    init(connection: io_connect_t = 9, answering status: IOReturn = kIOReturnSuccess) {
        (self.connection, self.status) = (connection, status)
        (events, event) = AsyncStream<Event>.makeStream()
    }

    func changes(_ acknowledgment: SystemSleep.Acknowledgment, bufferingNewest limit: Int = 16) throws(HostError) -> AsyncStream<SystemSleep.PowerChange> {
        try unsafe SystemSleep.powerChanges(
            acknowledgment: acknowledgment, bufferingPolicy: .bufferingNewest(limit),
            through: SystemSleep.Calls(
                open: { context in
                    self.context.withLock { held in held = UInt(bitPattern: context) }
                    return (self.connection, 5, 6)
                }, schedule: { _, _ in },
                answer: { _, answer, id in
                    self.event.yield(.answered(answer, id))
                    return self.status
                }, deregister: { _ in self.event.yield(.deregistered) }, destroy: { _ in self.event.yield(.destroyed) }, close: { _ in self.event.yield(.closed) }))
    }

    func send(_ messages: [SystemPowerMessage]) {
        messages.enumerated().forEach { id, message in unsafe SystemSleep.receive(message.rawValue, id, in: UnsafeMutableRawPointer(bitPattern: context.withLock(\.self))) }
    }

    func ended() async -> [Event] {
        event.finish()
        return await Array(events)
    }
}

private struct Assertions: Sendable {
    let timeouts = Recorded<Double?>()
    let released = Recorded<IOPMAssertionID>()

    func calls(releasing status: IOReturn = kIOReturnSuccess) -> SystemSleep.Assertion.Calls {
        SystemSleep.Assertion.Calls(
            create: { properties, id in
                timeouts.append(properties[kIOPMAssertionTimeoutKey] as? Double)
                id = 3
                return kIOReturnSuccess
            },
            setTimeout: { _, seconds in
                timeouts.append(seconds)
                return kIOReturnSuccess
            },
            release: { id in
                released.append(id)
                return status
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SystemSleepTests {

    // --- [POWER_CHANGES]

    @Test(arguments: [(SystemSleep.Acknowledgment.automatic, 2), (.manual, 0)]) func sleepWaitsForTheReaderThatAskedToAnswerAlone(
        acknowledgment: SystemSleep.Acknowledgment, answered: Int
    ) async throws {
        let system = PowerManagement()
        let changes = try system.changes(acknowledgment)
        let sent: [SystemPowerMessage] = [.canSleep, .willNotSleep, .willSleep, .willPowerOn, .hasPoweredOn]
        system.send(sent)
        let events = await system.ended()
        let messages = await Array(changes.prefix(sent.count).map(\.message))
        expectNoDifference(events, Array([PowerManagement.Event.answered(.allow, 0), .answered(.allow, 2)].prefix(answered)))
        expectNoDifference(messages, sent)
    }

    @Test func aChangeTakesOneAnswerAndOnlyIdleSleepAVeto() async throws {
        let system = PowerManagement()
        var changes = try system.changes(.manual).makeAsyncIterator()
        system.send([.canSleep, .willSleep])
        let (idle, forced) = try await (changes.requireNext(), changes.requireNext())
        try idle.vetoIdleSleep()
        try idle.vetoIdleSleep()
        #expect(throws: HostError.unsupported(.powerManagement)) { try idle.allow() }
        #expect(throws: HostError.unsupported(.powerManagement)) { try forced.vetoIdleSleep() }
        try forced.allow()
        let events = await system.ended()
        expectNoDifference(events, [.answered(.veto, 0), .answered(.allow, 1)])
    }

    @Test func aRefusedAnswerIsNotSentAgain() async throws {
        let system = PowerManagement(answering: kIOReturnNotPrivileged)
        var changes = try system.changes(.automatic).makeAsyncIterator()
        system.send([.canSleep])
        let change = try await changes.requireNext()
        #expect(throws: HostError.mach(.powerManagement, MachStatus(kIOReturnNotPrivileged))) { try change.allow() }
        let events = await system.ended()
        expectNoDifference(events, [.answered(.allow, 0)])
    }

    @Test func aChangeNobodyKeepsIsAllowed() async throws {
        let system = PowerManagement()
        let changes = try system.changes(.manual, bufferingNewest: 1)
        system.send([.canSleep, .canSleep])
        let events = await system.ended()
        expectNoDifference(events, [.answered(.allow, 0)])
        extendLifetime(changes)
    }

    @Test func aChangeHeldPastItsStreamKeepsTheConnectionUntilItIsAnswered() async throws {
        let system = PowerManagement()
        var events = system.events.makeAsyncIterator()
        var change: SystemSleep.PowerChange? = try await {
            var changes = try system.changes(.manual).makeAsyncIterator()
            system.send([.canSleep])
            return await changes.next()
        }()
        let retired = [await events.next(), await events.next()]
        try change?.allow()
        change = nil
        let answered = [await events.next(), await events.next()]
        expectNoDifference(retired + answered, [.deregistered, .destroyed, .answered(.allow, 0), .closed])
    }

    @Test func aRefusedRegistrationLeavesNothingToClose() async {
        let system = PowerManagement(connection: IO_OBJECT_NULL)
        #expect(throws: HostError.absent(.powerManagement)) { try system.changes(.automatic) }
        let events = await system.ended()
        expectNoDifference(events, [])
    }

    // --- [ASSERTIONS]

    @Test func statesItsTimeoutInSecondsWhenItIsMadeAndArmedAgain() throws {
        let assertions = Assertions()
        try SystemSleep.Assertion(.preventDiskIdle, reason: "tests", timeout: nil, through: assertions.calls()).release()
        let armed = try SystemSleep.Assertion(.preventDiskIdle, reason: "tests", timeout: .milliseconds(250), through: assertions.calls())
        try armed.rearm(timeout: .milliseconds(1_750))
        #expect(throws: HostError.outOfRange(.sleepAssertion("tests"), 0)) { try armed.rearm(timeout: .zero) }
        try armed.release()
        #expect(throws: HostError.outOfRange(.sleepAssertion("tests"), -1)) {
            try SystemSleep.Assertion(.preventDiskIdle, reason: "tests", timeout: .seconds(-1), through: assertions.calls()).release()
        }
        expectNoDifference(assertions.timeouts.elements, [nil, 0.25, 1.75])
        expectNoDifference(assertions.released.elements, [3, 3])
    }

    @Test func aFailedReleaseIsReportedAndNotTriedAgain() throws {
        let assertions = Assertions()
        #expect(throws: HostError.mach(.sleepAssertion("tests"), MachStatus(kIOReturnNotPermitted))) {
            try SystemSleep.Assertion(.preventDiskIdle, reason: "tests", timeout: nil, through: assertions.calls(releasing: kIOReturnNotPermitted)).release()
        }
        expectNoDifference(assertions.released.elements, [3])
    }

    @Test func listsWhatAProcessHoldsWhateverTheRowsOfOthers() throws {
        func row(_ kind: String, _ name: Any, level: Int = kIOPMAssertionLevelOn) -> [String: Any] { [kIOPMAssertionTypeKey: kind, kIOPMAssertionNameKey: name, kIOPMAssertionLevelKey: level] }
        let table: [pid_t: Any] = [7: [row("Kind", "b"), row("Kind", "a"), row("Kind", "a"), row("Other", "c"), row("Kind", "off", level: kIOPMAssertionLevelOff)], 8: [row("Kind", 5)]]
        expectNoDifference(try SystemSleep.assertions(of: 7, in: table), [.init(rawValue: "Kind"): ["a", "b"], .init(rawValue: "Other"): ["c"]])
        expectNoDifference(try SystemSleep.assertions(of: 9, in: table), [:])
        #expect(throws: HostError.self) { try SystemSleep.assertions(of: 8, in: table) }
    }

    @Test func codesAssertionsAsAnObjectKeyedByTheirType() throws {
        let coded = try JSONEncoder().encode([SystemSleep.Assertion.Kind.preventUserIdleSystemSleep: ["Playing audio"]])
        expectNoDifference(try JSONDecoder().decode([String: [String]].self, from: coded), [kIOPMAssertionTypePreventUserIdleSystemSleep: ["Playing audio"]])
    }

    // --- [REQUESTS]

    @Test func reportsARefusedSleepBeforeTheConnectionItCouldNotClose() {
        let failure = #expect(throws: HostError.self) { try SystemSleep.request(connect: { 9 }, sleep: { _ in kIOReturnNotPermitted }, close: { _ in kIOReturnBusy }) }
        expectNoDifference(failure?.errors, [kIOReturnNotPermitted, kIOReturnBusy].map { status in HostError.mach(.powerManagement, MachStatus(status)) })
        #expect(throws: HostError.absent(.powerManagement)) { try SystemSleep.request(connect: { IO_OBJECT_NULL }, sleep: { _ in kIOReturnSuccess }, close: { _ in kIOReturnSuccess }) }
    }
}
