internal import CoreGraphics
internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectPlayTests {
    private static let size = CGSize.square(100)

    @Test(arguments: [.max, 1000, 0, -1]) func theNewestEventsPlayUpToTheLimitOfAView(_ limit: Int) {
        let play = EffectPlay(origin: .center, onTap: false, limit: limit, margin: 0) { events in EffectChain(events.map { _ in Blur(radius: 4) }) }
        let events = (0..<200).map { index in EffectEvent(start: Double(index)) }
        let most = min(max(0, limit), 64)
        expectNoDifference(play.live(events, at: 200, in: Self.size), Array(events.suffix(most)))
    }

    @Test func anEventLeavesWhenItsEffectIsOver() {
        let play = EffectPlay(origin: .center, onTap: false, limit: 8, margin: 0) { events in EffectChain(events.map { ParticleSystem.celebration(at: $0.start) }) }
        let events = [EffectEvent(start: 0), EffectEvent(start: 1)]
        expectNoDifference(play.live(events, at: 1.5, in: Self.size), [events[1]])
    }
}
