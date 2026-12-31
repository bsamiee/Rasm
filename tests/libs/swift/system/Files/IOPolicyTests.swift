internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func onOwnThread<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) -> Deferred<Value, Failure> {
    let answer = Deferred<Value, Failure>()
    Thread.detachNewThread { answer.resolve(with: Result(catching: work)) }
    return answer
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct IOPolicyTests {
    @Test func aPolicyHoldsForItsWorkAloneThoughTheWorkFails() async {
        let answer = onOwnThread {
            let current = { getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD) }
            var policies = [current()]
            #expect(throws: Refusal()) {
                try IOPolicy.disk(.throttle).withApplied {
                    policies.append(current())
                    throw Refusal()
                }
            }
            return policies + [current()]
        }
        let policies = await answer.wait().get()
        expectNoDifference(policies, [policies[0], IOPOL_THROTTLE, policies[0]])
    }

    @Test func processScopesNestOnOneThreadAndRefuseAnotherWhileHeld() async {
        await #expect(processExitsWith: .success) {
            let current = { getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS) }
            func contend() throws(Errno) { try onOwnThread { () throws(Errno) in try IOPolicy.disk(.standard).apply(to: .process) }.wait().get() }
            let original = current()
            let policies = try IOPolicy.disk(.throttle).withApplied(to: .process) {
                let outer = current()
                let inner = try IOPolicy.disk(.utility).withApplied(to: .process) {
                    #expect(throws: Errno.resourceBusy) { try contend() }
                    return current()
                }
                #expect(throws: Errno.resourceBusy) { try contend() }
                return [outer, inner, current()]
            }
            expectNoDifference(policies, [IOPOL_THROTTLE, IOPOL_UTILITY, IOPOL_THROTTLE])
            #expect(current() == original)
            try contend()
        }
    }
}
