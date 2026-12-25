internal import CustomDump
internal import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import Processes
internal import Synchronization
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class PowerSystem: Sendable {
    private let received = Mutex<[HostQuery]>([])

    var answers: [HostQuery] { received.withLock(\.self) }

    func replies(_ status: IOReturn = kIOReturnSuccess) -> [HostQuery: @Sendable () -> IOReturn] {
        let reply = { @Sendable (answer: HostQuery) in
            self.received.withLock { received in received.append(answer) }
            return status
        }
        return [.allowPowerChange: { reply(.allowPowerChange) }, .cancelPowerChange: { reply(.cancelPowerChange) }]
    }

    func changes(
        _ acknowledgment: SystemSleep.Acknowledgment, of messages: [SystemSleep.PowerChange.Message] = [.canSleep, .willPowerOn, .willSleep], stop: @escaping @Sendable () -> Void = {}
    ) throws -> AsyncStream<SystemSleep.PowerChange> {
        try SystemSleep.powerChanges(
            acknowledgment: acknowledgment, bufferingPolicy: .bufferingNewest(16), answers: { _ in self.replies() },
            register: { receive in
                messages.enumerated().forEach { id, message in receive(message, id) }
                return stop
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SystemSleepTests {
    private func holds(_ kind: SystemSleep.Assertion.Kind, _ reason: String) throws -> Bool { try SystemSleep.assertions(of: .current())[kind]?.contains(reason) == true }

    @Test func listsAnAssertionOfItsProcessFromItsCreationToItsRelease() throws {
        let reason = UUID().uuidString
        let whileHeld = try withExtendedLifetime(SystemSleep.Assertion(.preventUserIdleSystemSleep, reason: reason)) { () throws in try holds(.preventUserIdleSystemSleep, reason) }
        #expect(whileHeld)
        #expect(try !holds(.preventUserIdleSystemSleep, reason))
    }

    @Test func leavesOutAnAssertionTurnedOff() throws {
        let reason = UUID().uuidString
        var id = IOPMAssertionID(kIOPMNullAssertionID)
        let created = unsafe IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
        try #require(created == kIOReturnSuccess)
        defer { _ = IOPMAssertionRelease(id) }
        #expect(try holds(.preventUserIdleDisplaySleep, reason))
        let turnedOff = IOPMAssertionSetProperty(id, kIOPMAssertionLevelKey as CFString, NSNumber(value: kIOPMAssertionLevelOff))
        try #require(turnedOff == kIOReturnSuccess)
        #expect(try !holds(.preventUserIdleDisplaySleep, reason))
    }

    @Test func aPowerChangeIsAnsweredOnceAndKeepsItsAnswer() throws {
        let system = PowerSystem()
        let change = SystemSleep.PowerChange(message: .canSleep, answers: system.replies())
        try change.allow()
        try change.allow()
        let refusal = #expect(throws: HostError.self) { try change.vetoIdleSleep() }
        expectNoDifference(refusal, .unsupported(.cancelPowerChange))
        expectNoDifference(system.answers, [.allowPowerChange])
    }

    @Test func anAnswerTheSystemRefusesIsAFailure() {
        let refusal = #expect(throws: HostError.self) { try SystemSleep.PowerChange(message: .canSleep, answers: PowerSystem().replies(kIOReturnNotPrivileged)).allow() }
        expectNoDifference(refusal, .mach(.allowPowerChange, MachStatus(kIOReturnNotPrivileged)))
    }

    @Test(arguments: [(.automatic, [.allowPowerChange, .allowPowerChange]), (.manual, [])] as [(SystemSleep.Acknowledgment, [HostQuery])]) func sleepWaitsForAManualReaderAlone(
        acknowledgment: SystemSleep.Acknowledgment, answers: [HostQuery]
    ) throws {
        let system = PowerSystem()
        try withExtendedLifetime(system.changes(acknowledgment)) { expectNoDifference(system.answers, answers) }
    }

    @Test func aManualReaderKeepsTheMachineAwake() async throws {
        let system = PowerSystem()
        var changes = try system.changes(.manual, of: [.canSleep]).makeAsyncIterator()
        let change = try #require(await changes.next(isolation: #isolation))
        try change.vetoIdleSleep()
        expectNoDifference(system.answers, [.cancelPowerChange])
    }

    @Test func changesItsReaderNeverTookHoldUpNoSleep() throws {
        let system = PowerSystem()
        do { _ = try system.changes(.manual) }
        expectNoDifference(system.answers, [.allowPowerChange, .allowPowerChange])
    }

    @Test func aReaderThatLeavesHearsNoMore() throws {
        let stops = Atomic(0)
        do { _ = try PowerSystem().changes(.automatic, stop: { stops.add(1, ordering: .relaxed) }) }
        expectNoDifference(stops.load(ordering: .relaxed), 1)
    }

    @Test func codesAssertionsAsAnObjectKeyedByTheirType() throws {
        let coded = try JSONEncoder().encode([SystemSleep.Assertion.Kind.preventUserIdleSystemSleep: ["Playing audio"]])
        expectNoDifference(try JSONDecoder().decode([String: [String]].self, from: coded), [kIOPMAssertionTypePreventUserIdleSystemSleep: ["Playing audio"]])
    }
}
