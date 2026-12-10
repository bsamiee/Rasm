internal import CoreGraphics
internal import CustomDump
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct StripAndDynamicsTests {
    @Test
    func waterFillsRemainingSpaceRespectingMinMaxCapsAndResolvesHiddenPeek() {
        let solved = StripAxisSolver.solve(
            [
                AxisSolveRequest(min: 100, max: 250, weight: 1),
                AxisSolveRequest(min: 100, max: 1000, weight: 1),
                AxisSolveRequest(min: 100, max: 1000, weight: 1),
            ],
            availableSpace: 1000,
            gap: 50,
            isTabbed: false,
        )
        expectNoDifference(solved, [250, 325, 325])

        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let hidden = HiddenWindowPlacementResolver.resolve(
            offscreenEdge: .minXEdge,
            windowSize: CGSize(width: 800, height: 600),
            displayFrame: main,
            otherDisplayFrames: [leftMonitor],
            peekSize: 1,
        )
        expectNoDifference(hidden.minX, main.maxX - 1)
    }

    @Test
    func criticallyDampedSpringConvergesRebasesSmoothlyAndEvaluatesCubicBezier() {
        let spring = SpringOscillator(value: 0, target: 400, velocity: 0, response: 0.35, dampingRatio: 1.0)
        let duration = spring.settlingDuration(threshold: 0.5)
        #expect(duration > 0.1 && duration < 3.0)
        let remainingDisplacement: Double = abs(spring.position(at: duration) - 400)
        #expect(remainingDisplacement <= 0.5)

        let rebased = spring.offsetBy(120)
        let rebasedDelta: Double = abs(rebased.position(at: 0.1) - (spring.position(at: 0.1) + 120))
        let tolerance: Double = 1e-6
        #expect(rebasedDelta < tolerance)

        expectNoDifference(CubicBezierCurve.easeOut.value(atProgress: 0), 0)
        expectNoDifference(CubicBezierCurve.easeOut.value(atProgress: 1), 1)
        #expect(CubicBezierCurve.easeOut.value(atProgress: 0.5) > 0.5)

        let clamped = StripOverscroll.rubberBand(offset: -200, within: 0...1000, limit: 120, factor: 0.55)
        #expect(clamped < 0 && clamped > -120)
    }

    @Test
    func consumesExpelsReordersAndCentersScrollableStripColumns() {
        let initial = StripWorkspace<Int>(
            columns: [
                StripColumn(members: [1]),
                StripColumn(members: [2]),
                StripColumn(members: [3]),
            ],
            viewport: ViewportState(activeColumnIndex: 1, viewOffset: 0),
        )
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

    @Test
    func reallocatesAfterOpposingCapsInsteadOfFreezingAnIncorrectShare() {
        let requests = [
            AxisSolveRequest(min: 40, max: 100),
            AxisSolveRequest(min: 0, max: 10),
            AxisSolveRequest(min: 0, max: 100),
        ]
        let spans = StripAxisSolver.solve(requests, availableSpace: 100, gap: 0, isTabbed: false)
        expectNoDifference(spans, [45, 10, 45])
    }

    @Test
    func shrinksPreferredSpansWhenOnlyTheirMinimaAndRemainingMemberCanFit() {
        let requests = [
            AxisSolveRequest(preferred: 80, min: 30),
            AxisSolveRequest(preferred: 40, min: 30),
            AxisSolveRequest(min: 20),
        ]
        let spans = StripAxisSolver.solve(requests, availableSpace: 100, gap: 5, isTabbed: false)
        expectNoDifference(spans, [40, 30, 20])
    }

    @Test
    func gridAndStripRespectTheSameBoundedAllocation() {
        let constraints = [
            SpanConstraint(min: 40, max: 100),
            SpanConstraint(min: 0, max: 10),
            SpanConstraint(min: 0, max: 100),
        ]
        expectNoDifference(GridTileSolver.allocateSpans(total: 120, constraints: constraints, gap: 10), [45, 10, 45])
        expectNoDifference(GridTileSolver.allocateSpans(total: 20, constraints: constraints), [40, 0, 0])
        expectNoDifference(GridTileSolver.allocateSpans(total: 240, constraints: constraints), [100, 10, 100])
    }

    @Test
    func focusesMembersCyclesWidthAndAlignsColumnsWithoutInvalidatingHeightCache() {
        let workspace = StripWorkspace(
            columns: [
                StripColumn(members: [1, 2], widthPolicy: .points(value: 300)),
                StripColumn(members: [3], widthPolicy: .points(value: 200)),
            ]
        )
        let bounds = CGRect(x: 10, y: 20, width: 500, height: 400)
        let leading = workspace.focusingColumn(1, viewportWidth: 500, gap: 10, alignment: .leading)
        let centered = workspace.focusingColumn(1, viewportWidth: 500, gap: 10, alignment: .center)
        let overflow = workspace.focusingColumn(1, viewportWidth: 500, gap: 10, alignment: .onOverflow)
        expectNoDifference(leading.viewport.viewOffset, 310)
        expectNoDifference(centered.viewport.viewOffset, 160)
        expectNoDifference(overflow.viewport.viewOffset, 10)

        let initial = workspace.resolveLayout(in: bounds, reusing: [:], gap: 10)
        expectNoDifference(initial.frames[1], CGRect(x: 10, y: 20, width: 300, height: 195))
        let focused = workspace.focusingMember(direction: .down)
        expectNoDifference(focused.columns[0].activeMemberIndex, 1)
        expectNoDifference(focused.axisSolveRevision, workspace.axisSolveRevision)
        let reused = focused.resolveLayout(in: bounds, reusing: initial.memo, gap: 10)
        expectNoDifference(reused.frames, initial.frames)
        expectNoDifference(reused.memo, initial.memo)

        let preset: [ProportionalSize] = [.points(value: 300), .points(value: 400)]
        let cycled = focused.cyclingColumnWidth(presets: preset)
        expectNoDifference(cycled.columns[0].widthPolicy, .points(value: 400))
        expectNoDifference(cycled.cyclingColumnWidth(presets: preset).columns[0].widthPolicy, .points(value: 300))
        let refreshed = cycled.resolveLayout(in: bounds, reusing: initial.memo, gap: 10)
        expectNoDifference(refreshed.frames[1], CGRect(x: 10, y: 20, width: 400, height: 195))
    }

    @Test
    func activeApplicationTilesOnlySelectedWindowsAcrossRowsAndOuterInsets() {
        let entries = (1...5).map { TileEntry(id: $0) }
        let tiled = GridTileSolver.tileActiveApp(
            entries,
            activeWindowIDs: [1, 3, 4],
            in: CGRect(x: 10, y: 20, width: 500, height: 300),
            columns: 2,
            gap: 10,
            padding: PaddingInsets(top: 20, bottom: 30, left: 40, right: 50),
        )
        expectNoDifference(
            tiled,
            [
                1: CGRect(x: 50, y: 40, width: 200, height: 120),
                3: CGRect(x: 260, y: 40, width: 200, height: 120),
                4: CGRect(x: 50, y: 170, width: 410, height: 120),
            ],
        )
    }
}
