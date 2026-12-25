internal import CustomDump
internal import IOKit
internal import IOKit.pwr_mgt
internal import Synchronization
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct UserActivityTests {
    @Test func renewsItsOneAssertionAndReleasesIt() throws {
        let held = Mutex<(next: IOPMAssertionID, live: Set<IOPMAssertionID>)>((1, []))
        let declare: @Sendable (inout IOPMAssertionID) -> IOReturn = { id in
            held.withLock { held in
                let renewed = held.live.contains(id)
                (id, held.next) = renewed ? (id, held.next) : (held.next, held.next + 1)
                held.live.insert(id)
            }
            return kIOReturnSuccess
        }
        do {
            var activity = try UserActivity(reason: "tests", declare: declare) { id in _ = held.withLock { held in held.live.remove(id) } }
            try activity.renew()
            try activity.renew()
            expectNoDifference(held.withLock(\.live), [1])
        }
        expectNoDifference(held.withLock(\.live), [])
    }
}
