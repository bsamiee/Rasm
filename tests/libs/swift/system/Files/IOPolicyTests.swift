internal import CustomDump
internal import Darwin
internal import Files
internal import Foundation
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [TESTS] ---------------------------------------------------------------------------

struct IOPolicyTests {
    @Test func aPolicyHoldsForItsWorkAloneThoughTheWorkFails() async {
        let current = { @Sendable in getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD) }
        let (policies, outcome) = await withCheckedContinuation { (reply: CheckedContinuation<([Int32], Result<Void, any Error>), Never>) in
            Thread.detachNewThread {
                var policies = [current()]
                let outcome = Result {
                    try IOPolicy.disk(.throttle).withApplied {
                        policies.append(current())
                        throw WorkError()
                    }
                }
                reply.resume(returning: (policies + [current()], outcome))
            }
        }
        #expect(throws: WorkError()) { try outcome.get() }
        expectNoDifference(policies, [policies[0], IOPOL_THROTTLE, policies[0]])
    }
}
