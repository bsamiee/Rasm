internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct RetouchTests {
    @Test(arguments: [(Retouch.film, 2), (.dust, 1)] as [(Retouch, Int)]) func aRepairTakesTheDonorsItsSearchLeavesRoomFor(repair: Retouch, room: Int) {
        let places = [room, room + 1].map { count in
            repair.with { repair in repair.donors = Array(repeating: .place(SIMD2(4, 0)), count: count) }.refusals(in: EffectFrame(size: CGSize(width: 100, height: 100))).map(\.place)
        }
        expectNoDifference(places, [[], ["donors"]])
    }
}
