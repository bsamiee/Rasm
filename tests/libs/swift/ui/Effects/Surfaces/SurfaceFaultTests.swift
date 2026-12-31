internal import Foundation
internal import Rendering
internal import Tagged
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceFaultTests {
    private static let hang = RenderingError.submissionFailed(1, NSError(domain: "IOGPUCommandQueueErrorDomain", code: 3))
    private static let shortage = RenderingError.submissionFailed(1, NSError(domain: "IOGPUCommandQueueErrorDomain", code: 8))

    private static func draws(_ demand: inout SurfaceDemand) -> Bool {
        let isWanted = demand.wantsFrame
        let attempt = demand.begin(at: 0)
        _ = demand.answer(attempt, isShown: true)
        _ = demand.end(attempt)
        _ = demand.retry(attempt)
        return isWanted
    }

    // --- [RECOVERY]

    @Test func aFrameThatHungIsNotSentAgainWhenItsWindowComesBack() {
        var demand = SurfaceDemand(.display)
        demand.faults.fail(Self.hang, of: demand.faults.content)
        demand.faults.recover(from: Self.hang)
        demand.faults.complete()
        demand.reset()
        demand.follow(.demand)
        demand.follow(.display)
        #expect(!demand.wantsFrame)
        #expect(demand.faults.refusal == Self.hang)
    }

    @Test func anotherValueIsDrawnOnceMoreAndASecondHangEndsTheProgram() {
        var demand = SurfaceDemand(.display)
        let answers = (0..<3).map { _ in
            demand.faults.fail(Self.hang, of: demand.faults.content)
            let hung = demand.wantsFrame
            demand.take(.value)
            return [hung, demand.wantsFrame]
        }
        #expect(answers == [[false, true], [false, false], [false, false]])
        demand.take(.program)
        #expect(demand.wantsFrame)
    }

    @Test func framesInFlightBehindAHangCountByTheirOwnValue() {
        var demand = SurfaceDemand(.display)
        demand.faults.fail(Self.hang, of: demand.faults.content)
        demand.faults.fail(Self.hang, of: demand.faults.content)
        demand.take(.value)
        #expect(demand.wantsFrame)
        demand.take(.value)
        demand.faults.fail(Self.hang, of: demand.faults.content - 1)
        #expect(!demand.wantsFrame)
    }

    @Test func missingMemoryIsTriedAgainAFewTimesInARow() {
        var demand = SurfaceDemand(.display)
        func attempts(_ count: Int) -> [Bool] {
            (0..<count).map { _ in
                demand.faults.fail(Self.shortage, of: demand.faults.content)
                demand.faults.recover(from: Self.shortage)
                return demand.wantsFrame
            }
        }
        let first = attempts(3)
        demand.faults.complete()
        #expect(first + attempts(4) == [true, true, true, true, true, true, false])
    }

    // --- [DEMAND]

    @Test func aFrameThatTookLongerThanItsRefreshIsStillShown() {
        var demand = SurfaceDemand(.display)
        let slow = demand.begin(at: 0)
        demand.complete(slow, overrun: 3)
        #expect(demand.allows(slow))
        let shown = demand.answer(slow, isShown: true)
        #expect(shown)
    }

    @Test func aStillSurfaceStopsDrawingAFrameTheScreenNeverShows() {
        var demand = SurfaceDemand(.demand)
        let drawn = (0..<5).map { _ in Self.draws(&demand) }
        #expect(drawn == [true, true, false, false, false])
        demand.take(.look)
        #expect(demand.wantsFrame)
    }

    @Test func aSurfaceWithAFullRingDrawsAgainOnceAFrameCompletes() {
        var demand = SurfaceDemand(.display)
        let hasRoomWhenFull = demand.hasRoom(inFlight: 3, of: 3)
        #expect(!hasRoomWhenFull)
        #expect(demand.wakesOnCompletion)
        let hasRoomAfterOne = demand.hasRoom(inFlight: 2, of: 3)
        #expect(hasRoomAfterOne)
        #expect(!demand.wakesOnCompletion)
    }

    @Test func contentOverASurfaceFollowsTheFrameThatShowsIt() {
        var demand = SurfaceDemand(.demand)
        let first = demand.begin(at: 0)
        demand.take(.look)
        #expect(!demand.isLatest(first))
        let endsFirst = demand.end(first)
        #expect(endsFirst)
        #expect(demand.awaitsFrame)
        let second = demand.begin(at: 0)
        #expect(demand.isLatest(second))
        _ = demand.answer(second, isShown: true)
        let endsSecond = demand.end(second)
        #expect(endsSecond)
        #expect(!demand.awaitsFrame)
    }

    @Test func aFrameBegunForAnotherSizeIsDrawnAnew() {
        var demand = SurfaceDemand(.demand)
        let old = demand.begin(at: 0)
        demand.take(.size)
        let (isShown, ends) = (demand.answer(old, isShown: true), demand.end(old))
        #expect(!isShown)
        #expect(!ends)
        #expect(!demand.allows(old))
        #expect(!demand.isCurrent(old))
        #expect(demand.wantsFrame)
        let next = demand.begin(at: 0)
        _ = demand.answer(next, isShown: true)
        let endsNext = demand.end(next)
        #expect(endsNext)
        #expect(!demand.wantsFrame)
    }

    @Test func aRequestTheScreenNeverShowsIsDrawnAgainWhenItsWindowComesBack() {
        let request = EffectPass.Cadence.request(UUID())
        var demand = SurfaceDemand(request)
        let drawn = (0..<5).map { _ in Self.draws(&demand) }
        #expect(drawn == [true, true, false, false, false])
        demand.follow(request, isShown: false)
        let isDrawnAgain = Self.draws(&demand)
        #expect(isDrawnAgain)
    }
}
