internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import PropertyBased
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplaySelectorTests {
    private static let row = ([(3, 3840), (1, 0), (2, 1920)] as [(CGDirectDisplayID, Int)]).map { id, x in
        Display(unobstructed: .init(id: Display.ID(rawValue: id), bounds: CGRect(x: x, y: 0, width: 1920, height: 1080), isMain: id == 1))
    }

    // --- [STEPPING]

    @Test func wrappingStaysInTheSameRowOrColumnRegardlessOfEnumerationOrder() {
        let displays = (0..<4).map { index in Display(unobstructed: .init(id: Display.ID(rawValue: UInt32(index)), bounds: CGRect(x: index % 2 * 800, y: index / 2 * 600, width: 800, height: 600))) }
        [displays, Array(displays.reversed())].forEach { screens in
            expectNoDifference(screens.neighbor(of: 3, toward: .right)?.id, 2)
            expectNoDifference(screens.neighbor(of: 3, toward: .down)?.id, 1)
        }
    }

    @Test(arguments: Direction.allCases) func aStepOnAGridLeadsToTheAdjoiningDisplayOrNowhere(direction: Direction) async {
        await propertyCheck(
            input: Gen.int(in: 1...4), Gen.int(in: 1...4), Gen.int(in: 0...15),
            perform: { columns, rows, cell in
                let displays = (0..<columns * rows).reversed().map { index in
                    let (column, row) = (index % columns, index / columns)
                    return Display(unobstructed: .init(id: Display.ID(rawValue: UInt32(index)), bounds: CGRect(x: column * 800, y: row * 600, width: 800, height: 600)))
                }
                let origin = cell % displays.count
                let (column, row) = (origin % columns + direction.step.dx, origin / columns + direction.step.dy)
                let adjoining = (0..<columns).contains(column) && (0..<rows).contains(row) ? Display.ID(rawValue: UInt32(row * columns + column)) : nil
                expectNoDifference(displays.neighbor(of: Display.ID(rawValue: UInt32(origin)), toward: direction, wraps: false)?.id, adjoining)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(Direction.left, 1), (.right, 3)] as [(Direction, Display.ID)]) func theOutermostDisplayStandsAtTheEndOfTheRow(edge: Direction, expected: Display.ID) {
        expectNoDifference(Self.row.outermost(toward: edge)?.id, expected)
    }

    @Test func outerEdgeRoutingFollowsSourceRowNotAnUnrelatedExteriorDisplay() {
        let upper = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600)))
        let source = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 0, y: 900, width: 500, height: 700)))
        let middle = Display(unobstructed: .init(id: 3, bounds: CGRect(x: 500, y: 1000, width: 900, height: 600)))
        let exterior = Display(unobstructed: .init(id: 4, bounds: CGRect(x: 1600, y: 1000, width: 800, height: 800)))
        let displays = [upper, exterior, source, middle]

        let sourceRight = displays.outermost(toward: .right, from: source.id)?.id
        let upperRight = displays.outermost(toward: .right, from: upper.id)?.id
        let exteriorLeft = displays.outermost(toward: .left, from: exterior.id)?.id
        expectNoDifference(sourceRight, exterior.id)
        expectNoDifference(upperRight, upper.id)
        expectNoDifference(exteriorLeft, source.id)
    }

    @Test func verticallyOverlappingMonitorsFormARowDespiteUnequalOrigins() {
        let right = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 1200, y: 0, width: 900, height: 900)))
        let left = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 0, y: 240, width: 1200, height: 700)))
        let lower = Display(unobstructed: .init(id: 3, bounds: CGRect(x: 0, y: 940, width: 900, height: 700)))

        expectNoDifference([right, lower, left].arranged(.rows, by: \.bounds).map(\.id), [2, 1, 3])
    }

    // --- [HOLDING]

    @Test(
        arguments: [
            (CGRect(x: 1700, y: 100, width: 1400, height: 800), 2), (CGRect(x: 1500, y: 100, width: 4000, height: 800), 1), (CGRect(x: 1920, y: -5000, width: 1400, height: 800), 1), (.zero, nil)
        ] as [(CGRect, Display.ID?)]) func aWindowBelongsToTheDisplayWithOverHalfOfItAndElseToTheMainOne(frame: CGRect, expected: Display.ID?)
    { expectNoDifference(Self.row.home(of: frame)?.id, expected) }

    @Test(
        arguments: [
            (CGRect(x: 0, y: 0, width: 1920, height: 1080), .inside), (CGRect(x: -10, y: 0, width: 1940, height: 1080), .contains),
            (CGRect(x: 1820, y: 980, width: 400, height: 300), .partial(area: 10_000)), (CGRect(x: 1920, y: 0, width: 400, height: 300), .disjoint)
        ] as [(CGRect, DisplayOverlap)]) func aFrameIsInsideAroundAcrossOrApartFromADisplay(frame: CGRect, expected: DisplayOverlap)
    { expectNoDifference(frame.overlap(with: CGRect(x: 0, y: 0, width: 1920, height: 1080)), expected) }

    @Test(arguments: [(false, 2, 2), (false, nil, nil), (false, 9, nil), (true, 2, 1), (true, nil, 1)] as [(Bool, Display.ID?, Display.ID?)])
    func theLockScreenTakesTheDisplayOfTheMenuBarWhateverWasChosen(isLocked: Bool, chosen: Display.ID?, expected: Display.ID?) {
        let displays = [
            Display(unobstructed: .init(id: 2, bounds: CGRect(x: 800, y: 0, width: 800, height: 600))),
            Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isMain: true))
        ]
        let session = LoginSession(onConsole: true, locked: isLocked, asleep: false)
        expectNoDifference(displays.display(chosen: chosen, during: session)?.id, expected)
    }

    @Test func aWindowSplitEquallyBelongsToTheMainDisplay() {
        let main = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isMain: true))
        let other = Display(unobstructed: .init(id: 9, bounds: CGRect(x: 800, y: 0, width: 800, height: 600)))
        let frame = CGRect(x: 700, y: 100, width: 200, height: 100)

        expectNoDifference([other, main].home(of: frame)?.id, main.id)
        expectNoDifference([main, other].home(of: frame, minimumShare: 0.4)?.id, main.id)
    }

    @Test(
        arguments: [(nil, CGVector.zero, 2), (1, .zero, 1), (2, CGVector(dx: -40, dy: 0), 2), (nil, CGVector(dx: 40, dy: 0), 1), (nil, CGVector(dx: -40, dy: 0), 2)]
            as [(Display.ID?, CGVector, Display.ID)]) func aCursorOnTheSeamStaysOnItsDisplayAndOtherwiseBelongsToTheOneItLeaves(previous: Display.ID?, velocity: CGVector, expected: Display.ID)
    {
        let left = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isMain: true))
        let right = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 800, y: 0, width: 800, height: 600)))
        let seam = CGPoint(x: 800, y: 300)
        expectNoDifference([left, right].display(at: seam, leaving: previous, moving: velocity)?.id, expected)
        expectNoDifference([right, left].display(at: seam, leaving: previous, moving: velocity)?.id, expected)
    }

    // --- [PADDING]

    @Test(arguments: [
        (Direction?.none, CGRect(x: 12, y: 68, width: 1704, height: 1039)), (.left, CGRect(x: 212, y: 68, width: 1504, height: 1039)), (.right, CGRect(x: 12, y: 68, width: 1504, height: 1039))
    ]) func paddingLeavesTheStageManagerStripOnTheEdgeThatShowsIt(edge: Direction?, expected: CGRect) {
        let display = Display(
            configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117), diagonalInches: 16.2), usableBounds: CGRect(x: 0, y: 38, width: 1728, height: 1079),
            stageManagerEdge: edge)
        let policy = PaddingPolicy(outer: PaddingInsets(top: 10, bottom: 10, left: 12, right: 12), externalBar: 20, minimumDiagonalInches: 14, stageManagerStrip: 200)
        expectNoDifference(display.paddedBounds(using: policy), expected)
    }

    @Test(arguments: [(Direction.left, CGRect(x: 130, y: 0, width: 1470, height: 1000)), (.right, CGRect(x: 0, y: 0, width: 1470, height: 1000))]) func windowsBeginBesideTheMeasuredStageManagerStrip(
        edge: Direction, expected: CGRect
    ) {
        let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1600, height: 1000)), usableBounds: CGRect(x: 0, y: 0, width: 1600, height: 1000), stageManagerEdge: edge)
        let thumbnails = [CGRect(x: 12, y: 200, width: 100, height: 80), CGRect(x: 12, y: 300, width: 110, height: 80)]
        let strip = edge == .left ? thumbnails : thumbnails.map { thumbnail in CGRect(x: 1600 - thumbnail.maxX, y: thumbnail.minY, width: thumbnail.width, height: thumbnail.height) }
        let others = [CGRect(x: 0, y: 0, width: 1600, height: 1000), CGRect(x: 700, y: 300, width: 110, height: 80), CGRect(x: 0, y: 0, width: 1, height: 1)]
        expectNoDifference(display.measuring(stageManagerWindows: others + strip).paddedBounds(), expected)
    }

    @Test func aStripHiddenForTheMomentKeepsItsLastMeasure() {
        let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1600, height: 1000)), usableBounds: CGRect(x: 0, y: 0, width: 1600, height: 1000), stageManagerEdge: .left)
        let extents = [display.measuring(stageManagerWindows: [], last: 122), display.measuring(stageManagerWindows: [])].map(\.stageManagerExtent)
        expectNoDifference(extents, [122, nil])
        expectNoDifference(display.measuring(stageManagerWindows: []).paddedBounds().minX, 190)
    }
}
