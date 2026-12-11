import CustomDump
import Darwin
import Errors
import Foundation
import IOKit
import IOKit.pwr_mgt
import Synchronization
import Testing

@testable import Host

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SystemSleepTests {
    @Test
    func parsesActiveAssertionsAndPerProcessAssertionsFromReply() throws {
        let statusReply: [String: Int] = [
            kIOPMAssertionTypePreventUserIdleSystemSleep: kIOPMAssertionLevelOn,
            kIOPMAssertionTypePreventUserIdleDisplaySleep: kIOPMAssertionLevelOff,
        ]
        expectNoDifference(try SystemSleep.parseAssertionsStatus(statusReply), [kIOPMAssertionTypePreventUserIdleSystemSleep])

        let perProcessReply: [NSNumber: [[String: Any]]] = [
            NSNumber(value: 4242): [
                [
                    kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleSystemSleep,
                    kIOPMAssertionNameKey: "BackgroundBuild",
                    kIOPMAssertionLevelKey: kIOPMAssertionLevelOn,
                ],
                [
                    kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleSystemSleep,
                    kIOPMAssertionNameKey: "InactiveHold",
                    kIOPMAssertionLevelKey: kIOPMAssertionLevelOff,
                ],
                [
                    kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleDisplaySleep,
                    kIOPMAssertionNameKey: "ActiveRender",
                    kIOPMAssertionLevelKey: kIOPMAssertionLevelOn,
                ],
            ]
        ]
        expectNoDifference(
            try SystemSleep.parseAssertionsByProcess(perProcessReply, pid: 4242),
            [
                kIOPMAssertionTypePreventUserIdleDisplaySleep: ["ActiveRender"],
                kIOPMAssertionTypePreventUserIdleSystemSleep: ["BackgroundBuild"],
            ],
        )
    }

    @Test
    func allowsPowerChangeOnceExplicitlyAndReleasesUnacknowledgedChangesOnDeinit() throws {
        let calls = Atomic<Int>(0)
        do {
            let explicit = SystemSleep.PowerChange(message: .canSleep) {
                calls.add(1, ordering: .relaxed)
                return kIOReturnSuccess
            }
            try explicit.allow()
            try explicit.allow()
        }
        expectNoDifference(calls.load(ordering: .relaxed), 1)

        do {
            let implicit = SystemSleep.PowerChange(message: .willSleep) {
                calls.add(1, ordering: .relaxed)
                return kIOReturnSuccess
            }
            _ = implicit.message
        }
        expectNoDifference(calls.load(ordering: .relaxed), 2)

        let failing = SystemSleep.PowerChange(message: .canSleep) { kIOReturnNotPrivileged }
        let thrown = #expect(throws: DomainError<HostReason>.self) { try failing.allow() }
        expectNoDifference(thrown?.reason, .mach(MachStatus(kIOReturnNotPrivileged)))
    }
}
