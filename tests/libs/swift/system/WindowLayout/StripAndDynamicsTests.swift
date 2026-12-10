import CoreGraphics
import CustomDump
import Testing
import WindowLayout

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
    func settlesCriticallyDampedSpringRebasesSmoothlyAndEvaluatesCubicBezier() {
        let spring = SpringOscillator(value: 0, target: 400, velocity: 0, response: 0.35, dampingRatio: 1.0)
        let settleTime = spring.settlingDuration(threshold: 0.5)
        #expect(settleTime > 0.1 && settleTime < 3.0)
        let settledDelta: Double = abs(spring.position(at: settleTime) - 400)
        #expect(settledDelta <= 0.5)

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
}
