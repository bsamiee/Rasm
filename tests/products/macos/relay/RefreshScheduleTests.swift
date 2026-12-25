internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Testing

@testable import Relay

// --- [TESTS] ---------------------------------------------------------------------------

struct RefreshScheduleTests {
    private let opened = ContinuousClock.now

    private func schedule(savesEnergy: Bool = false) -> RefreshSchedule {
        var schedule = RefreshSchedule()
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: savesEnergy))
        schedule.openMenu(at: opened)
        schedule.beginRead()
        return schedule
    }

    @Test(arguments: [(minutes: 1, wait: 5), (14, 5), (15, 15), (59, 15), (60, 30)]) func readsThinOutAfterTheMenuCloses(minutes: Int, wait: Int) {
        var (usual, saving) = (schedule(), schedule(savesEnergy: true))
        usual.closeMenu()
        saving.closeMenu()
        let now = (date: Date.testEpoch, instant: opened + .seconds(60 * minutes))
        expectNoDifference(usual.delay(until: nil, now: now), .seconds(60 * wait))
        expectNoDifference(saving.delay(until: nil, now: now), .seconds(60 * 30))
        expectNoDifference(usual.delay(until: .testEpoch.addingTimeInterval(9), now: now), .seconds(10))
    }

    @Test func openMenuReadsAtOnceAndThenEveryThreeMinutes() {
        var schedule = schedule()
        schedule.closeMenu()
        schedule.openMenu(at: opened)
        expectNoDifference(schedule.delay(until: nil, now: (.testEpoch, opened)), .zero)
        schedule.beginRead()
        expectNoDifference(schedule.delay(until: nil, now: (.testEpoch, opened)), .seconds(180))
    }

    @Test func sleepingDisplayStopsReadsAndItsWakeStartsOne() {
        var schedule = schedule()
        schedule.apply(.init(displayIsAwake: false, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(schedule.delay(until: .testEpoch, now: (.testEpoch, opened)), nil)
        schedule.apply(.init(displayIsAwake: true, networkIsReachable: true, savesEnergy: false))
        expectNoDifference(schedule.delay(until: nil, now: (.testEpoch, opened)), .zero)
    }
}
