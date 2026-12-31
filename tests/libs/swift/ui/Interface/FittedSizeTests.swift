internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Fitting {
    var size = FittedSize()
    var changes = 0
    var time = Duration.zero

    mutating func layOut(_ measured: CGSize, within room: CGSize? = CGSize(width: 1000, height: 800), after pause: Duration = .milliseconds(8)) -> Bool {
        let previous = size.value
        time += pause
        size.follow(measured, within: room, at: time)
        changes += previous == size.value ? 0 : 1
        return previous != size.value
    }

    mutating func settle(_ content: (CGSize) -> CGSize) -> Bool { (0..<10_000).contains { _ in !layOut(content(size.value ?? CGSize(width: 300, height: 100))) } }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct FittedSizeTests {
    @Test(arguments: [120, 240]) func aPanelWhoseSizeChangesItsContentComesToRestAtTheLargerOne(taller: CGFloat) {
        var panel = Fitting()
        let rests = panel.settle { panel in CGSize(width: 300, height: panel.height == 100 ? taller : 100) }
        #expect(rests)
        #expect(panel.size.value == CGSize(width: 300, height: taller))
        #expect(panel.changes < 10)
    }

    @Test func contentThatAlwaysAsksForMoreStopsAtTheRoomThereIs() {
        var panel = Fitting()
        let rests = panel.settle { panel in CGSize(width: panel.width, height: panel.height + 10) }
        #expect(rests)
        #expect(panel.size.value == CGSize(width: 300, height: 800))
    }

    @Test func aPanelFollowsAnAnimationThereAndBack() {
        var panel = Fitting()
        let heights: [CGFloat?] = Array(stride(from: 100, through: 400, by: 5)) + Array(stride(from: 395, through: 100, by: -5))
        let followed = heights.map { height in panel.layOut(CGSize(width: 300, height: height ?? 0)) ? panel.size.value?.height : nil }
        #expect(followed == heights)
    }

    @Test func aPanelFollowsEachClickOfAPersonWhoOpensAndClosesARow() {
        var panel = Fitting()
        let heights: [CGFloat] = (0..<40).map { $0.isMultiple(of: 2) ? 100 : 180 }
        let follows = heights.map { height in panel.layOut(CGSize(width: 300, height: height), after: .milliseconds(300)) }
        #expect(!follows.contains(false))
    }

    @Test func aHeldPanelFollowsItsContentAgainAfterARest() {
        var panel = Fitting()
        _ = panel.settle { panel in CGSize(width: 300, height: panel.height == 100 ? 200 : 100) }
        let follows = panel.layOut(CGSize(width: 300, height: 150), after: .seconds(2))
        #expect(follows)
        expectNoDifference(panel.size.value, CGSize(width: 300, height: 150))
    }
}
