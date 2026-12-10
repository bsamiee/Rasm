internal import Concurrency
internal import CustomDump
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct BroadcastTests {
    @Test
    func deliversToEachSubscriberAndEndsLateSubscribers() async {
        let broadcast = Broadcast<Int>()
        let first = broadcast.stream()
        broadcast.yield(1)
        let second = broadcast.stream(initial: 10)
        broadcast.yield(2)
        broadcast.finish()
        broadcast.yield(3)
        let late = broadcast.stream(initial: 20)

        let firstValues = await first.reduce(into: [Int]()) { values, value in values.append(value) }
        let secondValues = await second.reduce(into: [Int]()) { values, value in values.append(value) }
        let lateValues = await late.reduce(into: [Int]()) { values, value in values.append(value) }
        expectNoDifference(firstValues, [1, 2])
        expectNoDifference(secondValues, [10, 2])
        expectNoDifference(lateValues, [20])
    }

    @Test
    func appliesEachSubscribersBufferingPolicyIndependently() async {
        let broadcast = Broadcast<Int>()
        let newest = broadcast.stream(initial: 0, bufferingPolicy: .bufferingNewest(1))
        let oldest = broadcast.stream(initial: 0, bufferingPolicy: .bufferingOldest(1))
        broadcast.yield(1)
        broadcast.finish()
        let newestValues = await newest.reduce(into: [Int]()) { values, value in values.append(value) }
        let oldestValues = await oldest.reduce(into: [Int]()) { values, value in values.append(value) }
        expectNoDifference(newestValues, [1])
        expectNoDifference(oldestValues, [0])
    }
}
