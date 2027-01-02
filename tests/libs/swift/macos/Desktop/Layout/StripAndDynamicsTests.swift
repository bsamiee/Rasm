internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import PropertyBased
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct StripAndDynamicsTests {
    private static let pair = StripWorkspace(
        columns: [StripColumn(members: [1, 2], width: .points(value: 300)), StripColumn(members: [3], width: .points(value: 200))], in: CGSize(width: 500, height: 400),
        policy: StripLayoutPolicy(gap: CGSize(width: 10, height: 10)))

    private func workspace(_ codes: [Int]) -> StripWorkspace<Int> {
        let columns = codes.enumerated().map { index, code in StripColumn(members: index * 3...index * 3 + code % 3, width: .points(value: Double(200 + code % 5 * 50)), activeMemberIndex: code % 2) }
        return StripWorkspace(
            columns: columns, viewport: StripViewport(activeColumnIndex: codes[0] % codes.count, offset: Double(codes[0] % 700)), in: CGSize(width: 800, height: 600),
            policy: StripLayoutPolicy(gap: CGSize(width: 10, height: 10)))
    }

    // --- [SPANS]

    @Test func waterFillsRemainingSpaceRespectingMinMaxCapsAndResolvesHiddenPeek() {
        let solved = [SpanConstraint(min: 100, max: 250, weight: 1), SpanConstraint(min: 100, max: 1000, weight: 1), SpanConstraint(min: 100, max: 1000, weight: 1)].spans(in: 1000, gap: 50)
        expectNoDifference(solved, [250, 325, 325])

        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let hidden = CGRect(x: 560, y: 240, width: 800, height: 600).placement(beyond: .left, of: main, avoiding: [leftMonitor]) { _ in 1 }.frame
        expectNoDifference(hidden.minX, main.maxX - 1)
    }

    @Test func shrinksPreferredSpansWhenOnlyTheirMinimaAndRemainingMemberCanFit() {
        let requests = [SpanConstraint(preferred: 80, min: 30), SpanConstraint(preferred: 40, min: 30), SpanConstraint(min: 20)]
        let spans = requests.spans(in: 100, gap: 5)
        expectNoDifference(spans, [40, 30, 20])
    }

    @Test func allocatesBoundedSpansAcrossGapsUnderflowAndCaps() {
        let requests = [SpanConstraint(min: 40, max: 100), SpanConstraint(min: 0, max: 10), SpanConstraint(min: 0, max: 100)]
        expectNoDifference(requests.spans(in: 120, gap: 10), [45, 10, 45])
        expectNoDifference(requests.spans(in: 20, gap: 0), [40, 0, 0])
        expectNoDifference(requests.spans(in: 240, gap: 0), [100, 10, 100])
        let extreme = [SpanConstraint(min: 0, weight: .greatestFiniteMagnitude), SpanConstraint(min: 0, weight: .greatestFiniteMagnitude), SpanConstraint(min: 100, max: 100)]
        expectNoDifference(extreme.spans(in: 220, gap: 0), [60, 60, 100])
        let tinyWeight = [SpanConstraint(min: 0, max: 500, weight: .leastNormalMagnitude)]
        expectNoDifference(tinyWeight.spans(in: 120, gap: 0), [120])
        expectNoDifference(tinyWeight.spans(in: 600, gap: 0), [500])
    }

    // --- [COLUMNS]

    @Test func aWindowTakenIntoTheActiveColumnAndExpelledFromItStandsRightOfIt() async {
        await propertyCheck(
            input: Gen.int(in: 0...999).array(of: 1...6),
            perform: { codes in
                let strip = workspace(codes)
                strip.columns.filter { column in column.id != strip.activeColumn?.id }.flatMap(\.members).forEach { member in
                    let others = strip.columns.map { column in (isActive: column.id == strip.activeColumn?.id, members: column.members.filter { other in other != member }) }
                    let taken = strip.addingToActiveColumn(member)
                    expectNoDifference(taken.activeMember, member)
                    expectNoDifference(taken.columns.map(\.members), others.map { column in column.isActive ? column.members + [member] : column.members }.filter { members in !members.isEmpty })
                    let expelled = taken.movingActiveMemberToNewColumn()
                    expectNoDifference(expelled.activeMember, member)
                    expectNoDifference(
                        expelled.columns.map(\.members), others.flatMap { column in column.isActive ? [column.members, [member]] : [column.members] }.filter { members in !members.isEmpty })
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aTabbedColumnShowsItsActiveWindowAtFullHeightInFrontOfTheOthers() {
        let strip = StripWorkspace(columns: [StripColumn(members: [1, 2, 3], width: .points(value: 300), activeMemberIndex: 1), StripColumn(members: [4])], in: CGSize(width: 1000, height: 800))
        let tabbed = strip.togglingActiveColumnTabbed()
        expectNoDifference(tabbed.backgroundTabs, [1: 2, 3: 2])
        expectNoDifference([1, 2, 3].map { member in tabbed.frames()[member] }, Array(repeating: CGRect(x: 0, y: 0, width: 300, height: 800), count: 3))
        expectNoDifference(tabbed.togglingActiveColumnTabbed(), strip)
    }

    @Test(arguments: [(-1, [1, 3, 2, 4]), (-2, [3, 1, 2, 4]), (Int.min, [3, 1, 2, 4]), (1, [1, 2, 4, 3]), (Int.max, [1, 2, 4, 3])]) func aMovedColumnStaysActiveAndStopsAtTheEndOfTheStrip(
        offset: Int, expected: [Int]
    ) {
        let moved = StripWorkspace(columns: (1...4).map { member in StripColumn(members: [member]) }, viewport: StripViewport(activeColumnIndex: 2), in: CGSize(width: 1000, height: 800))
            .movingActiveColumn(by: offset)
        expectNoDifference(moved.columns.flatMap(\.members), expected)
        expectNoDifference(moved.activeMember, 3)
    }

    @Test(arguments: [(300, 400), (400, 300), (200, 300)] as [(Double, Double)]) func theWidthOfAColumnGoesRoundThePresetsFromTheFirst(width: Double, next: Double) {
        let strip = StripWorkspace(columns: [StripColumn(members: [1], width: .points(value: width))], in: CGSize(width: 1000, height: 800))
        expectNoDifference(strip.cyclingColumnWidth(presets: [.points(value: 300), .points(value: 400)]).activeColumn?.width, .points(value: next))
    }

    // --- [FOCUS]

    @Test func focusingAWindowActivatesItAndMovesNone() async {
        await propertyCheck(
            input: Gen.int(in: 0...999).array(of: 1...6),
            perform: { codes in
                let strip = workspace(codes)
                strip.columns.flatMap(\.members).forEach { member in
                    let focused = strip.focusing(member)
                    expectNoDifference(focused.activeMember, member)
                    expectNoDifference(focused.frames(), strip.frames())
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(.right, 4), (.down, 2), (.left, nil), (.up, nil)] as [(Direction, Int?)]) func stepsLeadAlongTheStripToTheNextColumnAndAcrossItToTheNextWindow(
        direction: Direction, expected: Int?
    ) {
        let strip = StripWorkspace(columns: [StripColumn(members: [1, 2]), StripColumn(members: [3, 4], activeMemberIndex: 1)], in: CGSize(width: 1000, height: 800))
        expectNoDifference(strip.neighbor(toward: direction), expected)
    }

    @Test(arguments: [(1, .leading, 310), (1, .center, 160), (1, .onOverflow, 10), (0, .center, 0), (0, .onOverflow, 0)] as [(Int, StripWorkspace<Int>.Alignment, Double)])
    func aFocusedColumnIsScrolledToItsAlignmentAndNeverPastTheStart(index: Int, alignment: StripWorkspace<Int>.Alignment, offset: Double) {
        expectNoDifference(Self.pair.focusingColumn(index, alignment: alignment).viewport, StripViewport(activeColumnIndex: index, offset: offset))
    }

    // --- [LAYOUT]

    @Test func windowsOfAColumnShareItsHeightAndTheGapSetsAllApart() {
        expectNoDifference(
            Self.pair.frames(from: CGPoint(x: 10, y: 20)),
            [1: CGRect(x: 10, y: 20, width: 300, height: 195), 2: CGRect(x: 10, y: 225, width: 300, height: 195), 3: CGRect(x: 320, y: 20, width: 200, height: 400)])
    }

    @Test(
        arguments: [
            (CGSize(width: 800, height: 600), 30, CGRect(x: 120, y: 0, width: 300, height: 600)), (CGSize(width: 400, height: 300), 10, CGRect(x: 100, y: 0, width: 300, height: 300)),
            (CGSize(width: 600, height: 900), 10, CGRect(x: 0, y: 120, width: 600, height: 300))
        ] as [(CGSize, Double, CGRect)]) func refittingKeepsTheActiveColumnInPlaceUnlessItWouldLeaveTheView(size: CGSize, gap: Double, expected: CGRect)
    {
        let strip = StripWorkspace(
            columns: (1...4).map { member in StripColumn(members: [member], width: .points(value: 300)) }, viewport: StripViewport(activeColumnIndex: 2, offset: 500),
            in: CGSize(width: 800, height: 600), policy: StripLayoutPolicy(gap: CGSize(width: 10, height: 10)))
        expectNoDifference(strip.fitted(to: size, policy: StripLayoutPolicy(gap: CGSize(width: gap, height: gap))).frames()[3], expected)
    }

    @Test func hidingWindowsLeavesTheActiveOneInPlaceAndShowingThemReturnsTheStrip() async {
        await propertyCheck(
            input: Gen.int(in: 0...999).array(of: 1...6), Gen.int(in: 0...0x3FFFF),
            perform: { codes, shown in
                let strip = workspace(codes)
                let projected = strip.retaining { member in member == strip.activeMember || shown >> member & 1 == 1 }
                expectNoDifference(projected.activeMember, strip.activeMember)
                let places = [projected, strip].map { strip in strip.activeMember.flatMap { member in strip.frames()[member]?.minX } }
                expectNoDifference(places[0], places[1])
                expectNoDifference(strip.scrolling(to: StripViewport()).following(projected), strip)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [([1, 2, 3], [1, 2, 3]), ([2, 3], [2, 3])] as [(Set<Int>, [Int])]) func aStripAsksAboutEachMemberOnce(kept: Set<Int>, members: [Int]) {
        var asked: [Int] = []
        let retained = Self.pair.retaining { member in
            asked.append(member)
            return kept.contains(member)
        }
        expectNoDifference(asked.sorted(), [1, 2, 3])
        expectNoDifference(retained.columns.flatMap(\.members), members)
    }

    @Test func columnsStandApartByTheirOwnGapAndByTheGapOfTheWindowsWithoutOne() {
        let strip = StripWorkspace(columns: (1...2).map { member in StripColumn(members: [member], width: .points(value: 300)) }, in: CGSize(width: 800, height: 600))
        let policies = [
            StripLayoutPolicy(gap: CGSize(width: 10, height: 10), columnGap: 40), StripLayoutPolicy(gap: CGSize(width: 10, height: 10)), StripLayoutPolicy(columnGap: 40), StripLayoutPolicy()
        ]
        expectNoDifference(policies.map { policy in strip.fitted(to: CGSize(width: 800, height: 600), policy: policy).tracks.map(\.start) }, [[0, 340], [0, 310], [0, 340], [0, 300]])
    }

    @Test func aStripGivenAnAxisGoesBackToChoosingByShape() {
        let size = CGSize(width: 800, height: 600)
        let strip = StripWorkspace(columns: [StripColumn(members: [1])], in: size, policy: StripLayoutPolicy(axis: .vertical))
        expectNoDifference([strip.axis, strip.fitted(to: size).axis, strip.fitted(to: size, policy: StripLayoutPolicy()).axis], [.vertical, .vertical, .horizontal])
    }

    // --- [ARRANGEMENTS]

    @Test func fullWidthCascadeWrapsOnlyAfterRunningOutOfVerticalSpace() {
        let bounds = CGRect(x: 10, y: 50, width: 300, height: 400)
        let windows: [(id: Int, frame: CGRect)] = (1...5).map { id in (id, .zero) }
        let heights: [ProportionalSize] = [.points(value: 150), .fraction(ratio: 0.375)]
        heights.forEach { height in
            let arrangement = WindowArrangement.cascade(.init(offset: CGVector(dx: 0, dy: -80), width: .fillRemaining, height: height))
            let frames = arrangement.frames(of: windows, in: bounds)
            expectNoDifference(windows.compactMap { window in frames[window.id] }, [300, 220, 140, 60, 300].map { y in CGRect(x: 10, y: y, width: 300, height: 150) })
            let fitted = arrangement.frames(of: windows, in: bounds, minimumSize: { _ in CGSize(width: 0, height: 300) })
            expectNoDifference(windows.compactMap { window in fitted[window.id]?.minY }, [150, 70, 150, 70, 150])
        }
    }

    @Test func activeApplicationTilesOnlySelectedWindowsAcrossRows() {
        let tiled = WindowArrangement.tile(lineLength: 2).frames(of: [1, 3, 4].map { id in (id, .zero) }, in: CGRect(x: 50, y: 40, width: 410, height: 250), gap: CGSize(width: 10, height: 10))
        expectNoDifference(tiled, [1: CGRect(x: 50, y: 40, width: 200, height: 120), 3: CGRect(x: 260, y: 40, width: 200, height: 120), 4: CGRect(x: 50, y: 170, width: 410, height: 120)])
    }
    @Test func verticalTilingStartsAtTheSelectedCorner() {
        let area = CGRect(x: 20, y: 30, width: 110, height: 90)
        let frames = WindowArrangement.tile(lineLength: 2, direction: .up, reverseLines: true).frames(of: [1, 2, 3].map { ($0, .zero) }, in: area, gap: CGSize(width: 10, height: 6))
        expectNoDifference(frames, [1: CGRect(x: 80, y: 78, width: 50, height: 42), 2: CGRect(x: 80, y: 30, width: 50, height: 42), 3: CGRect(x: 20, y: 30, width: 50, height: 90)])
    }
}
