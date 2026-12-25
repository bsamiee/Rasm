internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct StripAndDynamicsTests {
    @Test func waterFillsRemainingSpaceRespectingMinMaxCapsAndResolvesHiddenPeek() {
        let solved = [SpanConstraint(min: 100, max: 250, weight: 1), SpanConstraint(min: 100, max: 1000, weight: 1), SpanConstraint(min: 100, max: 1000, weight: 1)].spans(in: 1000, gap: 50)
        expectNoDifference(solved, [250, 325, 325])

        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let hidden = CGRect(x: 560, y: 240, width: 800, height: 600).parked(beyond: .left, of: main, peek: 1, avoiding: [leftMonitor])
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
    }

    @Test func consumesExpelsReordersAndCentersScrollableStripColumns() {
        let initial = StripWorkspace(
            columns: [StripColumn(members: [1]), StripColumn(members: [2]), StripColumn(members: [3])], viewport: StripViewport(activeColumnIndex: 1), in: CGSize(width: 1000, height: 800), gap: 10)
        let consumed = initial.neighbor(toward: .right).map(initial.consuming) ?? initial
        expectNoDifference(consumed.columns.map(\.members), [[1], [2, 3]])
        expectNoDifference(consumed.activeMember, 3)

        let toggled = consumed.togglingActiveColumnTabbed()
        expectNoDifference(toggled.backgroundTabs, [2: 3])

        let expelled = toggled.expellingActiveMember()
        expectNoDifference(expelled.columns.map(\.members), [[1], [2], [3]])
        expectNoDifference(expelled.activeMember, 3)

        let moved = expelled.movingActiveColumn(by: -2)
        expectNoDifference(moved.columns.map(\.members), [[3], [1], [2]])
        expectNoDifference(moved.focusingColumn(alignment: .center).viewport, StripViewport())
    }

    @Test func focusesMembersCyclesWidthAndAlignsColumns() {
        let workspace = StripWorkspace(
            columns: [StripColumn(members: [1, 2], width: .points(value: 300)), StripColumn(members: [3], width: .points(value: 200))], in: CGSize(width: 500, height: 400), gap: 10)
        expectNoDifference(workspace.focusingColumn(1, alignment: .leading).viewport.offset, 310)
        expectNoDifference(workspace.focusingColumn(1, alignment: .center).viewport.offset, 160)
        expectNoDifference(workspace.focusingColumn(1).viewport.offset, 10)

        let origin = CGPoint(x: 10, y: 20)
        let initial = workspace.frames(from: origin)
        expectNoDifference(initial[1], CGRect(x: 10, y: 20, width: 300, height: 195))
        let focused = workspace.neighbor(toward: .down).map(workspace.focusing) ?? workspace
        expectNoDifference(focused.activeMember, 2)
        expectNoDifference(focused.frames(from: origin), initial)

        let presets: [ProportionalSize] = [.points(value: 300), .points(value: 400)]
        let cycled = focused.cyclingColumnWidth(presets: presets)
        expectNoDifference(cycled.frames(from: origin)[1], CGRect(x: 10, y: 20, width: 400, height: 195))
        expectNoDifference(cycled.cyclingColumnWidth(presets: presets), focused)
    }

    @Test func refittingAndFilteringKeepTheActiveColumnWhereItIs() {
        let strip = StripWorkspace(
            columns: (1...4).map { member in StripColumn(members: [member], width: .points(value: 300)) }, viewport: StripViewport(activeColumnIndex: 2, offset: 500),
            in: CGSize(width: 800, height: 600), gap: 10)
        expectNoDifference(strip.frames()[3]?.minX, 120)
        expectNoDifference(strip.fitted(to: CGSize(width: 800, height: 600), gap: 30).frames()[3]?.minX, 120)
        expectNoDifference(strip.fitted(to: CGSize(width: 400, height: 300)).frames()[3]?.minX, 100)
        let projected = strip.retaining { member in member != 1 }
        expectNoDifference(projected.frames()[3]?.minX, 120)
        expectNoDifference(strip.scrolling(to: StripViewport()).following(projected), strip)
        expectNoDifference(strip.fitted(to: CGSize(width: 600, height: 900)).frames()[3], CGRect(x: 0, y: 120, width: 600, height: 300))
    }

    @Test func aGapBetweenWindowsLeavesAColumnGapThatWasSetApart() {
        let columns = (1...2).map { member in StripColumn(members: [member], width: .points(value: 300)) }
        let size = CGSize(width: 800, height: 600)
        expectNoDifference(StripWorkspace(columns: columns, in: size, gap: 8, columnGap: 40).fitted(to: size, gap: 10).tracks.map(\.start), [0, 340])
        expectNoDifference(StripWorkspace(columns: columns, in: size, gap: 8).fitted(to: size, gap: 10).tracks.map(\.start), [0, 310])
    }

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
        let tiled = WindowArrangement.tile(columns: 2).frames(of: [1, 3, 4].map { id in (id, .zero) }, in: CGRect(x: 50, y: 40, width: 410, height: 250), gap: 10)
        expectNoDifference(tiled, [1: CGRect(x: 50, y: 40, width: 200, height: 120), 3: CGRect(x: 260, y: 40, width: 200, height: 120), 4: CGRect(x: 50, y: 170, width: 410, height: 120)])
    }
}
