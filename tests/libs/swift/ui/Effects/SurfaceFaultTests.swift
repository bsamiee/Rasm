internal import Foundation
internal import Rendering
internal import Tagged
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceFaultTests {
    private static let hang = RenderingError.submissionFailed(1, NSError(domain: "IOGPUCommandQueueErrorDomain", code: 3))
    private static let shortage = RenderingError.submissionFailed(1, NSError(domain: "IOGPUCommandQueueErrorDomain", code: 8))

    private static func draws(_ requests: SurfacePresentationRequests) -> Bool { requests.needsFrame(for: .display) }

    @Test func aFrameThatHungIsNotSentAgainWhenItsWindowComesBack() {
        let requests = SurfacePresentationRequests(.display)
        requests.recordFaults { faults in
            faults.fail(Self.hang, of: faults.content)
            faults.recover(from: Self.hang)
            faults.complete()
        }
        requests.reset()
        requests.update(.demand)
        requests.update(.display)
        #expect(!Self.draws(requests))
        #expect(requests.refusal == Self.hang)
    }

    @Test func anotherValueIsDrawnOnceMoreAndASecondHangEndsTheProgram() {
        let requests = SurfacePresentationRequests(.display)
        let answers = (0..<3).map { _ in
            requests.recordFaults { faults in faults.fail(Self.hang, of: faults.content) }
            let hung = Self.draws(requests)
            requests.recordFaults { faults in faults.changeValue() }
            return [hung, Self.draws(requests)]
        }
        #expect(answers == [[false, true], [false, false], [false, false]])
        requests.recordFaults { faults in faults.replaceProgram() }
        #expect(Self.draws(requests))
    }

    @Test func framesInFlightBehindAHangCountByTheirOwnValue() {
        let requests = SurfacePresentationRequests(.display)
        requests.recordFaults { faults in
            faults.fail(Self.hang, of: faults.content)
            faults.fail(Self.hang, of: faults.content)
            faults.changeValue()
        }
        #expect(Self.draws(requests))
        requests.recordFaults { faults in
            faults.changeValue()
            faults.fail(Self.hang, of: faults.content - 1)
        }
        #expect(!Self.draws(requests))
    }

    @Test func missingMemoryIsTriedAgainAFewTimesInARow() {
        let requests = SurfacePresentationRequests(.display)
        let answers = [false, false, true, false, false, false, false].map { completes in
            requests.recordFaults { faults in
                faults.fail(Self.shortage, of: faults.content)
                faults.recover(from: Self.shortage)
                switch completes {
                case true: faults.complete()
                case false: ()
                }
            }
            return Self.draws(requests)
        }
        #expect(answers == [true, true, true, true, true, true, false])
    }

    @Test func aFrameThatTookLongerThanItsRefreshIsStillShown() throws {
        let requests = SurfacePresentationRequests(.display)
        let slow = SurfaceAttempt(generation: 0, revision: 0, content: 0, begun: ProcessInfo.processInfo.systemUptime - 1)
        try slow.validate(for: .display, requests: requests)
        #expect(requests.claim(slow, during: slow, for: .display) === slow)
    }

    @Test func aStillSurfaceStopsDrawingAFrameTheScreenNeverShows() {
        var demand = SurfaceDemand()
        let drawn = (0..<5).map { _ in
            let attempt = SurfaceAttempt(generation: 0, revision: demand.revision, content: 0, begun: 0)
            let needed = demand.needsFrame
            demand.accept(attempt)
            demand.retry(attempt)
            return needed
        }
        #expect(drawn == [true, true, false, false, false])
        demand.invalidate()
        #expect(demand.needsFrame)
    }

    @Test func aSurfaceWithAFullRingDrawsAgainOnceAFrameCompletes() {
        var schedule = SurfaceSchedule()
        let hasRoomWhenFull = schedule.hasRoom(for: true, inFlight: 3, of: 3)
        #expect(!hasRoomWhenFull)
        #expect(schedule.wakesOnCompletion(isContinuous: true))
        let hasRoomAfterOne = schedule.hasRoom(for: true, inFlight: 2, of: 3)
        #expect(hasRoomAfterOne)
        #expect(!schedule.wakesOnCompletion(isContinuous: true))
    }

    @Test func contentOverASurfaceFollowsTheFrameThatShowsIt() {
        var schedule = SurfaceSchedule()
        let first = schedule.begin(content: 0, at: 0)
        schedule.invalidate()
        #expect(!schedule.isLatest(first))
        #expect(schedule.end(first) && schedule.awaitsFrame(isContinuous: false))
        let second = schedule.begin(content: 0, at: 0)
        #expect(schedule.isLatest(second))
        schedule.accept(second)
        #expect(schedule.end(second) && !schedule.awaitsFrame(isContinuous: false))
    }

    @Test func aFrameBegunForAnotherSizeIsDrawnAnew() {
        var schedule = SurfaceSchedule()
        let old = schedule.begin(content: 0, at: 0)
        schedule.replaceTarget()
        schedule.accept(old)
        #expect(!old.isValid && !schedule.isCurrent(old) && !schedule.end(old))
        #expect(schedule.wantsFrame(isContinuous: false))
        let next = schedule.begin(content: 0, at: 0)
        schedule.accept(next)
        #expect(schedule.end(next) && !schedule.wantsFrame(isContinuous: false))
        schedule.stop()
        #expect(!schedule.wantsFrame(isContinuous: true))
    }

    @Test func aRequestTheScreenNeverShowsIsDrawnAgainWhenItsWindowComesBack() {
        let request = EffectPass.Cadence.request(UUID())
        let requests = SurfacePresentationRequests(request)
        func draws() -> Bool {
            let attempt = SurfaceAttempt(generation: 0, revision: 0, content: 0, begun: 0)
            defer { requests.retry(attempt) }
            return requests.needsFrame(for: request, claiming: attempt)
        }
        #expect((0..<5).map { _ in draws() } == [true, true, false, false, false])
        requests.hide()
        #expect(draws())
    }
}
