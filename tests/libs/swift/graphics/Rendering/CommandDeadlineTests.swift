internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandDeadlineTests {
    @Test func givesEachCommandItsWholeLimitOnceItIsTheOldest() {
        var deadline = CommandDeadline<Int>()
        (0..<100).forEach { id in deadline.committed(id, at: .zero) }
        let verdicts = (0..<100).map { id in
            let verdict = deadline.verdict(at: .milliseconds(100 * id + 99))
            deadline.completed(id, at: .milliseconds(100 * id + 100))
            return verdict
        }
        #expect(verdicts == [.waiting(.milliseconds(2_901))] + Array(repeating: .waiting(.milliseconds(2_901)), count: 99))
        #expect(deadline.verdict(at: .seconds(60)) == .idle)
    }

    @Test func givesTheOldestNoTimeForALaterCommandThatEndsFirst() {
        var deadline = CommandDeadline<Int>()
        deadline.committed(1, at: .zero)
        deadline.committed(2, at: .milliseconds(10))
        deadline.completed(2, at: .milliseconds(2_900))
        #expect(deadline.verdict(at: .milliseconds(2_999)) == .waiting(.milliseconds(1)))
        #expect(deadline.verdict(at: .seconds(3)) == .overdue(1))
    }

    @Test func startsAnewAfterAnIdleQueue() {
        var deadline = CommandDeadline<Int>()
        deadline.committed(1, at: .zero)
        deadline.completed(1, at: .milliseconds(5))
        deadline.committed(2, at: .seconds(60))
        #expect(deadline.verdict(at: .seconds(62)) == .waiting(.seconds(1)))
    }

    @Test(arguments: [Duration.zero, .seconds(-5)]) func treatsALimitWithoutTimeAsPassed(_ limit: Duration) {
        var deadline = CommandDeadline<Int>(limit: limit)
        deadline.committed(1, at: .seconds(9))
        #expect(deadline.verdict(at: .seconds(9)) == .overdue(1))
    }
}
