internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Testing

@testable internal import Relay

// --- [TESTS] ---------------------------------------------------------------------------

struct RefreshScheduleTests {
    private func schedule(savesEnergy: Bool = false, readAfter elapsed: TimeInterval = 0) -> RefreshSchedule {
        var schedule = RefreshSchedule()
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: savesEnergy))
        schedule.openMenu(at: .testEpoch)
        schedule.beginRead()
        schedule.endRead(at: .testEpoch + elapsed)
        return schedule
    }

    private func wait(_ schedule: RefreshSchedule, after elapsed: TimeInterval = 0, resets: [TimeInterval] = [], signInEnds: [TimeInterval] = []) -> Duration? {
        let now = Date.testEpoch + elapsed
        return schedule.next(resets: resets.map(now.addingTimeInterval), changes: signInEnds.map(now.addingTimeInterval), now: now)?.wait
    }

    @Test(arguments: [(minutes: 1, rest: 5), (14, 5), (15, 15), (59, 15), (60, 30)]) func readsThinOutAfterTheMenuCloses(minutes: Int, rest: Int) {
        let elapsed = TimeInterval(60 * minutes)
        var (usual, saving) = (schedule(readAfter: elapsed), schedule(savesEnergy: true, readAfter: elapsed))
        usual.closeMenu()
        saving.closeMenu()
        expectNoDifference(wait(usual, after: elapsed), .seconds(60 * rest))
        expectNoDifference(wait(saving, after: elapsed), .seconds(60 * 30))
    }

    @Test func openedMenuReadsAtOnceAndThenRestsBetweenReads() {
        var schedule = schedule()
        schedule.closeMenu()
        schedule.openMenu(at: .testEpoch)
        expectNoDifference(wait(schedule), .zero)
        schedule.beginRead()
        expectNoDifference(wait(schedule), .seconds(180))
        expectNoDifference(wait(schedule, after: 170), .seconds(10))
    }

    @Test func resetAheadComesFirstAndClockSetBackWaitsNoLonger() {
        expectNoDifference(wait(schedule(), resets: [-50, 9, 400]), .seconds(10))
        expectNoDifference(wait(schedule(), resets: [-50]), .seconds(180))
        expectNoDifference(wait(schedule(), after: -86_400), .seconds(180))
    }

    @Test func earlierResetCompetesWithARetryAndAnOfflineSignInExpiry() {
        var schedule = schedule()
        let reset = Date.testEpoch + 59
        let retry = Date.testEpoch + 30
        let expiry = Date.testEpoch + 9
        expectNoDifference(schedule.next(resets: [reset], retryAt: retry, changes: [], now: .testEpoch)?.wait, .seconds(30))
        expectNoDifference(schedule.next(resets: [reset], retryAt: retry, changes: [], now: retry)?.wait, .zero)
        expectNoDifference(schedule.next(resets: [reset], retryAt: reset + 2, changes: [], now: .testEpoch)?.wait, .seconds(60))
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: false, savesEnergy: true))
        let offline = schedule.next(resets: [reset], retryAt: retry, changes: [expiry], now: .testEpoch)
        expectNoDifference(offline?.reads, false)
        expectNoDifference(offline?.wait, .seconds(10))
    }

    @MainActor @Test(arguments: [(0, false), (1_799, false), (1_800, true), (-60, true)] as [(TimeInterval, Bool)]) func accountIsReadAgainAfterItsRestAndAfterAClockSetBack(
        elapsed: TimeInterval, isDue: Bool
    ) throws {
        let model = AccountModel(.init(account: try .named("ada")))
        model.recordUsage(AccountUsage(observedAt: .testEpoch), at: .testEpoch)
        expectNoDifference(model.needsUsage(at: .testEpoch + elapsed), isDue)
    }

    @Test func signInThatEndsWakesWithoutRead() {
        var schedule = schedule()
        let next = schedule.next(resets: [], changes: [.testEpoch.addingTimeInterval(20)], now: .testEpoch)
        expectNoDifference(next?.wait, .seconds(21))
        expectNoDifference(next?.reads, false)
        schedule.apply(.init(displayIsAwake: false, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(wait(schedule, signInEnds: [20]), .seconds(21))
    }

    @Test(arguments: [(false, true), (true, false)]) func sleepOrALostNetworkStopsReadsAndItsReturnStartsOne(displayIsAwake: Bool, networkIsReachable: Bool) {
        var schedule = schedule()
        schedule.apply(.init(displayIsAwake: displayIsAwake, networkIsReachable: networkIsReachable, savesEnergy: false))
        expectNoDifference(wait(schedule, resets: [1]), nil)
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(wait(schedule), .zero)
    }
}
