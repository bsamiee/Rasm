internal import CustomDump
internal import IOKit
internal import IOKit.pwr_mgt
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Declarations: Sendable {
    let renewed = Recorded<IOPMAssertionID>()
    let released = Recorded<IOPMAssertionID>()
    private let answers: Mutex<ArraySlice<(status: IOReturn, id: IOPMAssertionID)>>

    init(_ answers: (status: IOReturn, id: IOPMAssertionID)...) { self.answers = Mutex(answers[...]) }

    func activity(_ reason: String = "tests") throws(HostError) -> UserActivity {
        try UserActivity(
            reason: reason,
            declare: { id in
                self.renewed.append(id)
                let answer = self.answers.withLock { answers in answers.popFirst() }
                id = answer?.id ?? id
                return answer?.status ?? kIOReturnError
            },
            releaseID: { id in
                self.released.append(id)
                return kIOReturnSuccess
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct UserActivityTests {
    @Test func aRefusedRenewalKeepsTheIdentifierInForceAndTheLastOneIsReleased() throws {
        let declarations = Declarations((kIOReturnSuccess, 1), (kIOReturnNotPermitted, 3), (kIOReturnSuccess, 2))
        var activity = try declarations.activity()
        #expect(throws: HostError.mach(.sleepAssertion("tests"), MachStatus(kIOReturnNotPermitted))) { try activity.renew() }
        try activity.renew()
        try activity.release()
        expectNoDifference(declarations.renewed.elements, [0, 1, 1])
        expectNoDifference(declarations.released.elements, [2])
    }

    @Test(arguments: [(kIOReturnNotPermitted, 3), (kIOReturnSuccess, 0)] as [(IOReturn, IOPMAssertionID)]) func aFirstDeclarationWithoutAnIdentifierReleasesNothing(
        status: IOReturn, id: IOPMAssertionID
    ) {
        let declarations = Declarations((status, id))
        let query = HostQuery.sleepAssertion("tests")
        let expected = status == kIOReturnSuccess ? HostError.absent(query) : .mach(query, MachStatus(status))
        #expect(throws: expected) { _ = try declarations.activity() }
        expectNoDifference(declarations.released.elements, [])
    }

    @Test func aReasonHolds128CharactersWhateverTheirBytes() throws {
        try Declarations((kIOReturnSuccess, 1)).activity(String(repeating: "é", count: 128)).release()
        let long = String(repeating: "a", count: 129)
        #expect(throws: HostError.outOfRange(.sleepAssertion(long), 129)) { _ = try Declarations().activity(long) }
    }
}
