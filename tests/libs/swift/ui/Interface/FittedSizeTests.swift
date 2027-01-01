internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

final class FittedSizeTests {
    private let room = CGSize(width: 1000, height: 800)
    private var size = FittedSize()
    private var time = Duration.zero

    private func layOut(height: CGFloat, after pause: Duration = .milliseconds(8)) -> CGSize? {
        let previous = size.value
        time += pause
        size.follow(CGSize(width: 300, height: height), within: room, at: time)
        return previous == size.value ? nil : size.value
    }

    private func settle(within attempts: Int, _ height: (CGFloat) -> CGFloat) -> Bool { (0..<attempts).contains { _ in layOut(height: height(size.value?.height ?? 100)) == nil } }

    @Test(arguments: [120, 240]) func aPanelWhoseSizeChangesItsContentComesToRestAtTheLargerOne(taller: CGFloat) {
        let rests = settle(within: 10) { $0 == 100 ? taller : 100 }
        #expect(rests)
        #expect(size.value == CGSize(width: 300, height: taller))
    }

    @Test func contentThatAlwaysAsksForMoreStopsAtTheRoomThereIs() {
        let step: CGFloat = 10
        let rests = settle(within: Int(room.height / step) + 1) { $0 + step }
        #expect(rests)
        #expect(size.value == CGSize(width: 300, height: room.height))
    }

    @Test func aPanelFollowsAnAnimationThereAndBack() {
        let opening: [CGFloat] = Array(stride(from: 100, through: 400, by: 5))
        let heights = opening + opening.dropLast().reversed()
        let followed = heights.compactMap { layOut(height: $0)?.height }
        #expect(followed == heights)
    }

    @Test func aPanelFollowsEachClickOfAPersonWhoOpensAndClosesARow() {
        let heights: [CGFloat] = (0..<40).map { $0.isMultiple(of: 2) ? 100 : 180 }
        let followed = heights.compactMap { layOut(height: $0, after: .milliseconds(300))?.height }
        #expect(followed == heights)
    }

    @Test func aHeldPanelFollowsItsContentAgainAfterARest() {
        let rests = settle(within: 10) { $0 == 100 ? 200 : 100 }
        #expect(rests)
        expectNoDifference(layOut(height: 150, after: .seconds(2)), CGSize(width: 300, height: 150))
    }
}
