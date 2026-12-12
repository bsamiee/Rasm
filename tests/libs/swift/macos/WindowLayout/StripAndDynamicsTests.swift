internal import CoreGraphics
internal import CustomDump
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct StripAndDynamicsTests {
    @Test func waterFillsRemainingSpaceRespectingMinMaxCapsAndResolvesHiddenPeek() {
        let solved = [AxisSolveRequest(min: 100, max: 250, weight: 1), AxisSolveRequest(min: 100, max: 1000, weight: 1), AxisSolveRequest(min: 100, max: 1000, weight: 1)].spans(in: 1000, gap: 50)
        expectNoDifference(solved, [250, 325, 325])

        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let hidden = CGRect(x: 560, y: 240, width: 800, height: 600).parked(beyond: .left, of: main, peek: 1, avoiding: [leftMonitor])
        expectNoDifference(hidden.minX, main.maxX - 1)
    }

    @Test func criticallyDampedSpringConvergesAndOverscrollStaysWithinLimit() {
        let dynamics = StripDynamicsPolicy(response: 0.35, dampingRatio: 1.0, settlingThreshold: 0.5)
        let duration = dynamics.springDuration(displacement: -400, velocity: 0)
        #expect(duration > 0.1 && duration < 3.0)
        let remainingDisplacement: Double = abs(dynamics.spring(displacement: -400, velocity: 0, at: duration).displacement)
        #expect(remainingDisplacement <= 0.5)

        let clamped = dynamics.rubberBand(-200, within: 0...1000)
        #expect(clamped < 0 && clamped > -120)
    }

    @Test func consumesExpelsReordersAndCentersScrollableStripColumns() {
        let initial = StripWorkspace<Int>(columns: [StripColumn(members: [1]), StripColumn(members: [2]), StripColumn(members: [3])], viewport: ViewportState(activeColumnIndex: 1, viewOffset: 0))
        let consumed = initial.consumingNeighbor(direction: .right)
        expectNoDifference(consumed.columns.map(\.members), [[1], [2, 3]])
        expectNoDifference(consumed.viewport.activeColumnIndex, 1)

        let toggled = consumed.togglingActiveColumnTabbed()
        expectNoDifference(toggled.columns[1].style, .tabbed)

        let expelled = toggled.expellingActiveMember()
        expectNoDifference(expelled.columns.map(\.members), [[1], [2], [3]])
        expectNoDifference(expelled.viewport.activeColumnIndex, 2)

        let moved = expelled.movingActiveColumn(by: -2)
        expectNoDifference(moved.columns.map(\.members), [[3], [1], [2]])

        let centered = moved.centeringActiveColumn(viewportWidth: 1000, gap: 10)
        expectNoDifference(centered.viewport.activeColumnIndex, 0)
        expectNoDifference(centered.viewport.viewOffset, 0)
    }

    @Test func reallocatesAfterOpposingCapsInsteadOfFreezingAnIncorrectShare() {
        let requests = [AxisSolveRequest(min: 40, max: 100), AxisSolveRequest(min: 0, max: 10), AxisSolveRequest(min: 0, max: 100)]
        let spans = requests.spans(in: 100, gap: 0)
        expectNoDifference(spans, [45, 10, 45])
    }

    @Test func shrinksPreferredSpansWhenOnlyTheirMinimaAndRemainingMemberCanFit() {
        let requests = [AxisSolveRequest(preferred: 80, min: 30), AxisSolveRequest(preferred: 40, min: 30), AxisSolveRequest(min: 20)]
        let spans = requests.spans(in: 100, gap: 5)
        expectNoDifference(spans, [40, 30, 20])
    }

    @Test func allocatesBoundedSpansAcrossGapsUnderflowAndCaps() {
        let requests = [AxisSolveRequest(min: 40, max: 100), AxisSolveRequest(min: 0, max: 10), AxisSolveRequest(min: 0, max: 100)]
        expectNoDifference(requests.spans(in: 120, gap: 10), [45, 10, 45])
        expectNoDifference(requests.spans(in: 20, gap: 0), [40, 0, 0])
        expectNoDifference(requests.spans(in: 240, gap: 0), [100, 10, 100])
    }

    @Test func focusesMembersCyclesWidthAndAlignsColumns() {
        let workspace = StripWorkspace(columns: [StripColumn(members: [1, 2], widthPolicy: .points(value: 300)), StripColumn(members: [3], widthPolicy: .points(value: 200))])
        let bounds = CGRect(x: 10, y: 20, width: 500, height: 400)
        let leading = workspace.focusingColumn(1, viewportWidth: 500, gap: 10, alignment: .leading)
        let centered = workspace.focusingColumn(1, viewportWidth: 500, gap: 10, alignment: .center)
        let overflow = workspace.focusingColumn(1, viewportWidth: 500, gap: 10, alignment: .onOverflow)
        expectNoDifference(leading.viewport.viewOffset, 310)
        expectNoDifference(centered.viewport.viewOffset, 160)
        expectNoDifference(overflow.viewport.viewOffset, 10)

        let initial = workspace.resolveLayout(in: bounds, gap: 10)
        expectNoDifference(initial[1], CGRect(x: 10, y: 20, width: 300, height: 195))
        let focused = workspace.focusingMember(direction: .down)
        expectNoDifference(focused.columns[0].activeMemberIndex, 1)
        expectNoDifference(focused.resolveLayout(in: bounds, gap: 10), initial)

        let preset: [ProportionalSize] = [.points(value: 300), .points(value: 400)]
        let cycled = focused.cyclingColumnWidth(presets: preset)
        expectNoDifference(cycled.columns[0].widthPolicy, .points(value: 400))
        expectNoDifference(cycled.cyclingColumnWidth(presets: preset).columns[0].widthPolicy, .points(value: 300))
        expectNoDifference(cycled.resolveLayout(in: bounds, gap: 10)[1], CGRect(x: 10, y: 20, width: 400, height: 195))
    }

    @Test func activeApplicationTilesOnlySelectedWindowsAcrossRows() {
        let windows: [(id: Int, frame: CGRect, minSize: CGSize, maxSize: CGSize?)] = (1...5).map { id in (id, .zero, .zero, nil) }
        let tiled = WindowArrangement.tile(columns: 2).frames(of: windows.filter { window in [1, 3, 4].contains(window.id) }, in: CGRect(x: 50, y: 40, width: 410, height: 250), gap: 10)
        expectNoDifference(tiled, [1: CGRect(x: 50, y: 40, width: 200, height: 120), 3: CGRect(x: 260, y: 40, width: 200, height: 120), 4: CGRect(x: 50, y: 170, width: 410, height: 120)])
    }
}
