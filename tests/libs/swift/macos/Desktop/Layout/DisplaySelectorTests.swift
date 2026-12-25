internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplaySelectorTests {
    @Test func wrappingStaysInTheSameRowOrColumnRegardlessOfEnumerationOrder() {
        let displays = (0..<4).map { index in Display(unobstructed: .init(id: Display.ID(rawValue: UInt32(index)), bounds: CGRect(x: index % 2 * 800, y: index / 2 * 600, width: 800, height: 600))) }
        [displays, Array(displays.reversed())].forEach { screens in
            expectNoDifference(Display.directionalTarget(from: 3, direction: .right, in: screens)?.id, 2)
            expectNoDifference(Display.directionalTarget(from: 3, direction: .down, in: screens)?.id, 1)
        }
    }

    @Test func resolvesDirectionalTargetsWrappingAcrossEdgesAndStackOverlap() {
        let left = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true))
        let center = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080)))
        let right = Display(unobstructed: .init(id: 3, bounds: CGRect(x: 3840, y: 0, width: 1920, height: 1080)))
        let displays = [right, left, center]

        expectNoDifference(Display.directionalTarget(from: 1, direction: .right, in: displays)?.id, 2)
        expectNoDifference(Display.directionalTarget(from: 3, direction: .right, in: displays, wrap: true)?.id, 1)
        expectNoDifference(Display.directionalTarget(from: 3, direction: .right, in: displays, wrap: false)?.id, nil)
        expectNoDifference(Display.outerEdgeDisplay(for: .left, in: displays)?.id, 1)
        expectNoDifference(Display.outerEdgeDisplay(for: .right, in: displays)?.id, 3)

        let spanning = CGRect(x: 1700, y: 100, width: 1400, height: 800)
        expectNoDifference(Display.stackTarget(for: spanning, in: displays)?.id, 2)
        expectNoDifference(CGRect(x: 100, y: 100, width: 400, height: 400).overlap(with: left.bounds), .inside)
    }

    @Test func outerEdgeRoutingFollowsSourceRowNotAnUnrelatedExteriorDisplay() {
        let upper = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600)))
        let source = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 0, y: 900, width: 500, height: 700)))
        let middle = Display(unobstructed: .init(id: 3, bounds: CGRect(x: 500, y: 1000, width: 900, height: 600)))
        let exterior = Display(unobstructed: .init(id: 4, bounds: CGRect(x: 1600, y: 1000, width: 800, height: 800)))
        let displays = [upper, exterior, source, middle]

        let sourceRight = Display.outerEdgeDisplay(for: .right, in: displays, from: source.id)?.id
        let upperRight = Display.outerEdgeDisplay(for: .right, in: displays, from: upper.id)?.id
        let exteriorLeft = Display.outerEdgeDisplay(for: .left, in: displays, from: exterior.id)?.id
        expectNoDifference(sourceRight, exterior.id)
        expectNoDifference(upperRight, upper.id)
        expectNoDifference(exteriorLeft, source.id)
    }

    @Test func verticallyOverlappingMonitorsFormARowDespiteUnequalOrigins() {
        let right = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 1200, y: 0, width: 900, height: 900)))
        let left = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 0, y: 240, width: 1200, height: 700)))
        let lower = Display(unobstructed: .init(id: 3, bounds: CGRect(x: 0, y: 940, width: 900, height: 700)))

        expectNoDifference(Display.zOrdered([right, lower, left], bounds: \.bounds).map(\.id), [2, 1, 3])
    }

    @Test func stackTargetPrefersMainDisplayWhenTheWindowIsEquallySplit() {
        let main = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isMain: true))
        let other = Display(unobstructed: .init(id: 9, bounds: CGRect(x: 800, y: 0, width: 800, height: 600)))
        let frame = CGRect(x: 700, y: 100, width: 200, height: 100)

        expectNoDifference(Display.stackTarget(for: frame, in: [other, main])?.id, main.id)
        expectNoDifference(Display.stackTarget(for: frame, in: [main, other], minimumOverlapFraction: 0.4)?.id, main.id)
    }

    @Test(arguments: [
        (DisplayDirection?.none, CGRect(x: 12, y: 68, width: 1704, height: 1039)), (.left, CGRect(x: 212, y: 68, width: 1504, height: 1039)), (.right, CGRect(x: 12, y: 68, width: 1504, height: 1039))
    ]) func paddingLeavesTheStageManagerStripOnTheEdgeThatShowsIt(edge: DisplayDirection?, expected: CGRect) {
        let display = Display(
            configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117), diagonalInches: 16.2), usableBounds: CGRect(x: 0, y: 38, width: 1728, height: 1079),
            stageManagerEdge: edge)
        let policy = PaddingPolicy(outer: PaddingInsets(top: 10, bottom: 10, left: 12, right: 12), externalBar: 20, minimumDiagonalInches: 14, stageManagerStrip: 200)
        expectNoDifference(display.paddedBounds(using: policy), expected)
    }
}
