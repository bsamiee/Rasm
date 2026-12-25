internal import CoreGraphics
internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectPlayTests {
    private static let size = CGSize(width: 100, height: 100)

    private static func celebrates(limit: Int) -> EffectPlay {
        EffectPlay(origin: .center, onTap: false, limit: limit, margin: 0) { events in
            EffectChain.buildArray(events.map { event in EffectChain.buildExpression(CelebrationBurst(startTime: event.start)) })
        }
    }

    @Test func theNewestEventsPlayAndTheOldestGoesFirst() {
        let events = (0..<9).map { index in EffectEvent(start: Double(index) / 100) }
        expectNoDifference(Self.celebrates(limit: 8).live(events, at: 0.1, in: Self.size), Array(events.dropFirst()))
    }

    @Test(arguments: [.max, 1000, 0, -1]) func aPlayHoldsAViewToSixtyFourEffects(_ limit: Int) {
        let play = EffectPlay(origin: .center, onTap: false, limit: limit, margin: 0) { events in
            EffectChain.buildArray(events.map { _ in EffectChain.buildExpression(BlurEffect.Backdrop(radius: 4)) })
        }
        let events = (0..<200).map { index in EffectEvent(start: Double(index)) }
        let most = min(max(0, limit), 64)
        expectNoDifference([play.live(events, at: 200, in: Self.size).count, play.slots], [most, most])
    }

    @Test func anEventLeavesWhenItsEffectIsOver() {
        let events = [EffectEvent(start: 0), EffectEvent(start: 1)]
        expectNoDifference(Self.celebrates(limit: 8).live(events, at: 1.5, in: Self.size), [events[1]])
    }

    @Test func aChainShowsEachOfItsSteps() {
        let chain = EffectChain {
            CelebrationBurst(startTime: 0)
            ParticleSystem.snow
        }
        expectNoDifference(chain.steps.map { step in step.resolvedPasses(context: .idle, budget: .full).count }, [1, 2])
        expectNoDifference(chain.steps.last, chain)
    }
}
