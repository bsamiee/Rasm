internal import CoreGraphics
internal import CustomDump
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct DisplayFrameTests {
    @Test
    func clockwiseDisplayOrderCrossesAnExteriorGapBeforeEnteringTheCenter() {
        let size = CGSize(width: 1920, height: 1080)
        let displays = (0..<9).map { index in
            let column = index % 3
            let row = index / 3
            let x = column == 2 && row < 2 ? 4600 : column * 1920
            return DisplayFrame(
                id: UInt32(index + 1),
                bounds: CGRect(origin: CGPoint(x: x, y: row * 1080), size: size),
                scale: 1,
                isMain: index == 0,
            )
        }
        let ids = DisplayFrame.clockwise(displays.reversed(), id: \.id, bounds: \.bounds).map(\.id)
        let expected: [UInt32] = [1, 2, 3, 6, 9, 8, 7, 4, 5]
        expectNoDifference(ids, expected)
    }

    @Test
    func resolvesDirectionalTargetsWrappingAcrossEdgesAndStackOverlap() {
        let left = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let center = DisplayFrame(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        let right = DisplayFrame(id: 3, bounds: CGRect(x: 3840, y: 0, width: 1920, height: 1080))
        let displays = [right, left, center]

        expectNoDifference(DisplayFrame.directionalTarget(from: 1, direction: .right, in: displays)?.id, 2)
        expectNoDifference(DisplayFrame.directionalTarget(from: 3, direction: .right, in: displays, wrap: true)?.id, 1)
        expectNoDifference(DisplayFrame.directionalTarget(from: 3, direction: .right, in: displays, wrap: false)?.id, nil)
        expectNoDifference(DisplayFrame.outerEdgeDisplay(for: .minXEdge, in: displays)?.id, 1)
        expectNoDifference(DisplayFrame.outerEdgeDisplay(for: .maxXEdge, in: displays)?.id, 3)

        let spanning = CGRect(x: 1700, y: 100, width: 1400, height: 800)
        expectNoDifference(DisplayFrame.stackTarget(for: spanning, in: displays)?.id, 2)
        expectNoDifference(DisplayFrame.classifyOverlap(frame: CGRect(x: 100, y: 100, width: 400, height: 400), with: left.bounds), .inside)
    }

    @Test
    func appliesPaddingPolicyStageManagerStripClampAndNotchGate() {
        let notched = DisplayFrame(
            id: 1,
            bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            usableBounds: CGRect(x: 0, y: 38, width: 1728, height: 1079),
            diagonalInches: 16.2,
            isMain: true,
            isBuiltIn: true,
        )
        let policy = PaddingPolicy(outer: PaddingInsets(top: 10, bottom: 10, left: 12, right: 12), externalBar: 20, windowGap: 8, ignoreNotch: false, minimumDiagonalInches: 14)
        let padded = notched.paddedBounds(using: policy, stageManagerStripWidth: 500)
        expectNoDifference(padded, CGRect(x: 262, y: 68, width: 1454, height: 1039))
    }

    @Test
    func outerEdgeRoutingFollowsSourceRowNotAnUnrelatedExteriorDisplay() {
        let upper = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        let source = DisplayFrame(id: 2, bounds: CGRect(x: 0, y: 900, width: 500, height: 700))
        let middle = DisplayFrame(id: 3, bounds: CGRect(x: 500, y: 1000, width: 900, height: 600))
        let exterior = DisplayFrame(id: 4, bounds: CGRect(x: 1600, y: 1000, width: 800, height: 800))
        let displays = [upper, exterior, source, middle]

        let sourceRight = DisplayFrame.outerEdgeDisplay(for: .maxXEdge, from: source.id, in: displays)?.id
        let upperRight = DisplayFrame.outerEdgeDisplay(for: .maxXEdge, from: upper.id, in: displays)?.id
        let exteriorLeft = DisplayFrame.outerEdgeDisplay(for: .minXEdge, from: exterior.id, in: displays)?.id
        expectNoDifference(sourceRight, exterior.id)
        expectNoDifference(upperRight, upper.id)
        expectNoDifference(exteriorLeft, source.id)
    }

    @Test
    func verticallyOverlappingMonitorsFormARowDespiteUnequalOrigins() {
        let right = DisplayFrame(id: 1, bounds: CGRect(x: 1200, y: 0, width: 900, height: 900))
        let left = DisplayFrame(id: 2, bounds: CGRect(x: 0, y: 240, width: 1200, height: 700))
        let lower = DisplayFrame(id: 3, bounds: CGRect(x: 0, y: 940, width: 900, height: 700))

        expectNoDifference(DisplayFrame.zOrdered([right, lower, left]).map(\.id), [2, 1, 3])
    }

    @Test
    func stackTargetPrefersMainDisplayWhenTheWindowIsEquallySplit() {
        let main = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isMain: true)
        let other = DisplayFrame(id: 9, bounds: CGRect(x: 800, y: 0, width: 800, height: 600))
        let frame = CGRect(x: 700, y: 100, width: 200, height: 100)

        expectNoDifference(DisplayFrame.stackTarget(for: frame, in: [other, main])?.id, main.id)
        expectNoDifference(DisplayFrame.stackTarget(for: frame, in: [main, other], minimumOverlapFraction: 0.4)?.id, main.id)
    }
}
