internal import Concurrency
internal import CustomDump
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct QueueDeadlineTests {
    @Test func givesEachItemItsWholeLimitOnceItIsTheOldest() {
        var deadline = QueueDeadline<Int>(limit: .seconds(3))
        (0..<100).forEach { id in deadline.added(id, at: .zero) }
        let verdicts = (0..<100).map { id in
            let verdict = deadline.verdict(at: .milliseconds(100 * id + 99))
            deadline.completed(id, at: .milliseconds(100 * id + 100))
            return verdict
        }
        expectNoDifference(verdicts.filter { verdict in verdict != .waiting(.milliseconds(2_901)) }, [])
        #expect(deadline.verdict(at: .seconds(60)) == .idle)
    }

    @Test func givesTheOldestNoTimeForALaterItemThatEndsFirst() {
        var deadline = QueueDeadline<Int>(limit: .seconds(3))
        deadline.added(1, at: .zero)
        deadline.added(2, at: .milliseconds(10))
        deadline.completed(2, at: .milliseconds(2_900))
        #expect(deadline.verdict(at: .milliseconds(2_999)) == .waiting(.milliseconds(1)))
        #expect(deadline.verdict(at: .seconds(3)) == .overdue(1))
    }

    @Test func startsAnewAfterAnIdleQueue() {
        var deadline = QueueDeadline<Int>(limit: .seconds(3))
        deadline.added(1, at: .zero)
        deadline.completed(1, at: .milliseconds(5))
        deadline.added(2, at: .seconds(60))
        #expect(deadline.verdict(at: .seconds(62)) == .waiting(.seconds(1)))
    }

    @Test(arguments: [Duration.zero, .seconds(-5)]) func treatsALimitWithoutTimeAsPassed(_ limit: Duration) {
        var deadline = QueueDeadline<Int>(limit: limit)
        deadline.added(1, at: .seconds(9))
        #expect(deadline.verdict(at: .seconds(9)) == .overdue(1))
    }
}
