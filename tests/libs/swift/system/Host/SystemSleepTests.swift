internal import CustomDump
internal import Darwin
internal import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import Processes
internal import Synchronization
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct SystemSleepTests {
    @Test func listsAnAssertionOfItsProcessFromItsCreationToItsRelease() throws {
        let (type, reason) = (kIOPMAssertionTypePreventUserIdleSystemSleep, UUID().uuidString)
        let isListed = { () throws in try SystemSleep.assertions(of: getpid())[type]?.contains(reason) == true }
        let whileHeld = try withExtendedLifetime(SystemSleep.Assertion(.preventUserIdleSystemSleep, reason: reason), isListed)
        #expect(whileHeld)
        #expect(try !isListed())
    }

    @Test func leavesOutAnAssertionTurnedOff() throws {
        let (type, reason) = (kIOPMAssertionTypePreventUserIdleDisplaySleep, UUID().uuidString)
        let isListed = { () throws in try SystemSleep.assertions(of: getpid())[type]?.contains(reason) == true }
        var id = IOPMAssertionID(kIOPMNullAssertionID)
        let created = unsafe IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
        try #require(created == kIOReturnSuccess)
        defer { _ = IOPMAssertionRelease(id) }
        #expect(try isListed())
        let turnedOff = IOPMAssertionSetProperty(id, kIOPMAssertionLevelKey as CFString, NSNumber(value: kIOPMAssertionLevelOff))
        try #require(turnedOff == kIOReturnSuccess)
        #expect(try !isListed())
    }

    @Test func allowsAPowerChangeOnceAndWhenItIsDropped() throws {
        let calls = Atomic(0)
        let allow: @Sendable () -> IOReturn = {
            calls.add(1, ordering: .relaxed)
            return kIOReturnSuccess
        }
        do {
            let change = SystemSleep.PowerChange(message: .canSleep, allowAction: allow)
            try change.allow()
            try change.allow()
            let refusal = #expect(throws: HostError.self) { try change.vetoIdleSleep() }
            expectNoDifference(refusal?.reason, .unsupported(.cancelPowerChange))
        }
        expectNoDifference(calls.load(ordering: .relaxed), 1)
        do { _ = SystemSleep.PowerChange(message: .willSleep, allowAction: allow) }
        expectNoDifference(calls.load(ordering: .relaxed), 2)
        let failure = #expect(throws: HostError.self) { try SystemSleep.PowerChange(message: .canSleep) { kIOReturnNotPrivileged }.allow() }
        expectNoDifference(failure?.reason, .mach(.allowPowerChange, MachStatus(kIOReturnNotPrivileged)))
    }
}
