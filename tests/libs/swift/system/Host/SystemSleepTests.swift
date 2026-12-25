internal import CustomDump
internal import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import Processes
internal import Synchronization
internal import Testing

@testable internal import Host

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

    @Test func allowsAPowerChangeOnceAndWhenItIsDropped() throws {
        let calls = Atomic(0)
        let allow: [HostQuery: @Sendable () -> IOReturn] = [
            .allowPowerChange: {
                calls.add(1, ordering: .relaxed)
                return kIOReturnSuccess
            }
        ]
        do {
            let change = SystemSleep.PowerChange(message: .canSleep, answers: allow)
            try change.allow()
            try change.allow()
            let refusal = #expect(throws: HostError.self) { try change.vetoIdleSleep() }
            expectNoDifference(refusal, .unsupported(.cancelPowerChange))
        }
        expectNoDifference(calls.load(ordering: .relaxed), 1)
        do { _ = SystemSleep.PowerChange(message: .willSleep, answers: allow) }
        expectNoDifference(calls.load(ordering: .relaxed), 2)
        let failure = #expect(throws: HostError.self) { try SystemSleep.PowerChange(message: .canSleep, answers: [.allowPowerChange: { kIOReturnNotPrivileged }]).allow() }
        expectNoDifference(failure, .mach(.allowPowerChange, MachStatus(kIOReturnNotPrivileged)))
    }

    @Test(
        arguments: [
            (.automatic, [.allowPowerChange, .allowPowerChange], [.allowPowerChange, .allowPowerChange], .unsupported(.cancelPowerChange)), (.manual, [], [.cancelPowerChange, .allowPowerChange], nil)
        ] as [(SystemSleep.Acknowledgment, [HostQuery], [HostQuery], HostError?)]) func answersEachPowerChangeOnceAndStopsWithItsReader(
            acknowledgment: SystemSleep.Acknowledgment, unread: [HostQuery], answers: [HostQuery], refusal: HostError?
        ) async throws
    {
        let sent = Mutex<[HostQuery]>([])
        let (stops, stopped) = AsyncStream<Void>.makeStream()
        do {
            let answer: @Sendable (HostQuery) -> @Sendable () -> IOReturn = { answer in
                {
                    sent.withLock { sent in sent.append(answer) }
                    return kIOReturnSuccess
                }
            }
            let changes = try SystemSleep.powerChanges(
                acknowledgment: acknowledgment, bufferingPolicy: .bufferingNewest(16), answers: { _ in [.allowPowerChange: answer(.allowPowerChange), .cancelPowerChange: answer(.cancelPowerChange)] },
                register: { receive in
                    [.canSleep, .willPowerOn, .willSleep].enumerated().forEach { id, message in receive(message, id) }
                    return { stopped.yield() }
                })
            expectNoDifference(sent.withLock(\.self), unread)
            var reader = changes.makeAsyncIterator()
            let change = try #require(await reader.next(isolation: #isolation))
            do throws(HostError) {
                try change.vetoIdleSleep()
                expectNoDifference(refusal, nil)
            } catch { expectNoDifference(error, refusal) }
        }
        _ = await stops.first { _ in true }
        expectNoDifference(sent.withLock(\.self), answers)
    }

    @Test func codesAssertionsAsAnObjectKeyedByTheirType() throws {
        let coded = try JSONEncoder().encode([SystemSleep.Assertion.Kind.preventUserIdleSystemSleep: ["Playing audio"]])
        expectNoDifference(try JSONDecoder().decode([String: [String]].self, from: coded), [kIOPMAssertionTypePreventUserIdleSystemSleep: ["Playing audio"]])
    }
}
