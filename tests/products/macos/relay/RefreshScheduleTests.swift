internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Testing

@testable import Relay

// --- [TESTS] ---------------------------------------------------------------------------

struct RefreshScheduleTests {
    private let opened = ContinuousClock.now

    private func schedule(savesEnergy: Bool = false, readAfter elapsed: Duration = .zero) -> RefreshSchedule {
        var schedule = RefreshSchedule()
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: savesEnergy))
        schedule.openMenu(at: opened)
        schedule.beginRead()
        schedule.endRead(at: opened + elapsed)
        return schedule
    }

    private func wait(_ schedule: RefreshSchedule, after elapsed: Duration = .zero, resets: [TimeInterval] = [], signInEnds: [TimeInterval] = []) -> Duration? {
        schedule.next(resets: resets.map(Date.testEpoch.addingTimeInterval), signInEnds: signInEnds.map(Date.testEpoch.addingTimeInterval), now: (.testEpoch, opened + elapsed))?.wait
    }

    @Test(arguments: [(minutes: 1, rest: 5), (14, 5), (15, 15), (59, 15), (60, 30)]) func readsThinOutAfterTheMenuCloses(minutes: Int, rest: Int) {
        let elapsed = Duration.seconds(60 * minutes)
        var (usual, saving) = (schedule(readAfter: elapsed), schedule(savesEnergy: true, readAfter: elapsed))
        usual.closeMenu()
        saving.closeMenu()
        expectNoDifference(wait(usual, after: elapsed), .seconds(60 * rest))
        expectNoDifference(wait(saving, after: elapsed), .seconds(60 * 30))
    }

    @Test func openedMenuReadsAtOnceAndThenRestsBetweenReads() {
        var schedule = schedule()
        schedule.closeMenu()
        schedule.openMenu(at: opened)
        expectNoDifference(wait(schedule), .zero)
        schedule.beginRead()
        expectNoDifference(wait(schedule), .seconds(180))
        expectNoDifference(wait(schedule, after: .seconds(170)), .seconds(10))
    }

    @Test func resetAheadComesFirstAndPassedOneIsIgnored() {
        expectNoDifference(wait(schedule(), resets: [-50, 9, 400]), .seconds(10))
        expectNoDifference(wait(schedule(), resets: [-50]), .seconds(180))
    }

    @Test func signInThatEndsWakesWithoutRead() {
        var schedule = schedule()
        let next = schedule.next(resets: [], signInEnds: [.testEpoch.addingTimeInterval(20)], now: (.testEpoch, opened))
        expectNoDifference(next?.wait, .seconds(21))
        expectNoDifference(next?.reads, false)
        schedule.apply(.init(displayIsAwake: false, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(wait(schedule, signInEnds: [20]), .seconds(21))
    }

    @Test func sleepingDisplayStopsReadsAndItsWakeStartsOne() {
        var schedule = schedule()
        schedule.apply(.init(displayIsAwake: false, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(wait(schedule, resets: [1]), nil)
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(wait(schedule), .zero)
    }
}
