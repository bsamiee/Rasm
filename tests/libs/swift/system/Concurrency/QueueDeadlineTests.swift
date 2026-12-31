internal import Concurrency
internal import CustomDump
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct QueueDeadlineTests {
    @Test func givesEachItemItsWholeLimitOnceItIsTheOldest() {
        var deadline = QueueDeadline<Int>(limit: .seconds(3))
        let jobs = 0..<100
        jobs.forEach { id in deadline.added(id, at: .zero) }
        let verdicts = jobs.map { id in
            let verdict = deadline.verdict(at: .milliseconds(100 * id + 99))
            deadline.completed(id, at: .milliseconds(100 * id + 100))
            return verdict
        }
        expectNoDifference(verdicts, Array(repeating: .waiting(.milliseconds(2_901)), count: jobs.count))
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

    @Test func completingJustInTimeGivesTheFollowerItsFullInterval() {
        var deadline = QueueDeadline<Int>(limit: .seconds(3))
        deadline.added(1, at: .zero)
        deadline.added(2, at: .milliseconds(10))
        deadline.completed(1, at: .milliseconds(2_999))
        #expect(deadline.verdict(at: .seconds(3)) == .waiting(.milliseconds(2_999)))
        #expect(deadline.verdict(at: .milliseconds(5_998)) == .waiting(.milliseconds(1)))
        #expect(deadline.verdict(at: .milliseconds(5_999)) == .overdue(2))
    }

    @Test func completionRetiresEveryOccurrenceAndIgnoresUnknownWork() {
        var deadline = QueueDeadline<Int>(limit: .seconds(3))
        [1, 2, 1, 3].forEach { deadline.added($0, at: .zero) }
        deadline.completed(2, at: .seconds(1))
        deadline.completed(9, at: .seconds(1))
        #expect(deadline.verdict(at: .seconds(1)) == .waiting(.seconds(2)))
        deadline.completed(1, at: .seconds(2))
        #expect(deadline.verdict(at: .seconds(5)) == .overdue(3))
        deadline.completed(3, at: .seconds(5))
        #expect(deadline.verdict(at: .seconds(5)) == .idle)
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
