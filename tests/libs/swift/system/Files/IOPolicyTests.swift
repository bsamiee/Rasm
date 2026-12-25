internal import Darwin
internal import Files
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [TESTS] ---------------------------------------------------------------------------

struct IOPolicyTests {
    @Test func aPolicyHoldsForItsWorkAloneThoughTheWorkFails() throws {
        let current = { getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD) }
        let before = current()
        var during: Int32?
        #expect(throws: WorkError()) {
            try IOPolicy.disk(.throttle).withApplied {
                during = current()
                throw WorkError()
            }
        }
        #expect(during == IOPOL_THROTTLE)
        #expect(current() == before)
    }
}
