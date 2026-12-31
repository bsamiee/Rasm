internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Desktop
internal import Observation
internal import PropertyBased
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class Feed {
    let loads = Call<Int, Int>.held()
    let screens: CGFloat = 2
    var length: CGFloat = 200
    var next: Int? = 1
    var loading: Int?
    var isNearEnd: Bool?
    var pages: [Int] = []

    func host() -> NSView { Offscreen().host(FeedList(feed: self), size: CGSize(width: 100, height: 100)) }
}

private struct FeedList: View {
    @Bindable var feed: Feed

    var body: some View {
        let screens = feed.screens
        ScrollView { Color.clear.frame(height: feed.length) }.scrollPrefetch(feed.next, within: screens, loading: $feed.loading, load: feed.loads.dependency) { _, page in
            do { feed.pages.append(try page.get()) } catch { Issue.record(error) }
        }.onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.isNear(.bottom, within: screens)
        } action: { _, near in
            feed.isNearEnd = near
        }
    }
}

private func wheel(_ phase: NSEvent.Phase, at time: Double, delta: CGFloat = -5, coasts: Bool = false) -> WheelSample {
    WheelSample(delta: delta, isPrecise: true, phase: phase, isMomentum: coasts, timestamp: .seconds(time))
}

private func scroll(_ samples: [WheelSample], from start: Int, in held: WheelSequence<Int> = .idle) -> (sequence: WheelSequence<Int>, positions: [Int]) {
    let steps = samples.reductions((sequence: held, position: start, consumed: false)) { previous, sample in
        previous.sequence.receiving(sample, position: previous.position, advance: { $0 + 1 }, finalize: { $0 * 10 }) ?? previous
    }
    return (steps.last?.sequence ?? held, steps.dropFirst().map(\.position))
}

@MainActor private func editor(isRightToLeft: Bool = false) -> EditorTextController {
    let editor = EditorTextController()
    editor.scrollView.frame = CGRect(x: 0, y: 0, width: 300, height: 220)
    editor.scrollView.isRightToLeft = isRightToLeft
    editor.scrollView.leadingGutterView = NSHostingView(rootView: Color.clear.frame(width: 40, height: 220))
    editor.scrollView.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 260, height: 500))
    editor.scrollView.tile()
    return editor
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ScrollingTests {

    // --- [WHEEL]

    @Test(
        arguments: [
            (
                [
                    wheel(.began, at: 1), wheel(.changed, at: 1.01), wheel(.ended, at: 1.02, delta: 0), wheel(.began, at: 1.05, coasts: true), wheel(.changed, at: 1.06, coasts: true),
                    wheel(.ended, at: 1.07, delta: 0, coasts: true)
                ], [1, 2, 2, 3, 4, 40]
            ), ([wheel(.began, at: 1), wheel(.ended, at: 1.02, delta: 0), wheel(.began, at: 1.2, coasts: true)], [1, 1, 10]),
            ([wheel(.began, at: 1), wheel(.changed, at: 1.01), wheel(.cancelled, at: 1.02)], [1, 2, 20]), ([wheel([], at: 1), wheel([], at: 2)], [10, 110])
        ] as [([WheelSample], [Int])]) func aScrollMovesWithEachDeltaAndSettlesOnceAtItsEnd(samples: [WheelSample], positions: [Int])
    { expectNoDifference(scroll(samples, from: 0).positions, positions) }

    @Test func aPositionSetByOthersDuringAScrollStays() {
        let began = scroll([wheel(.began, at: 1)], from: 0)
        let rest = scroll([wheel(.changed, at: 1.01), wheel(.ended, at: 1.02, delta: 0), wheel(.ended, at: 1.05, coasts: true)], from: 50, in: began.sequence)
        expectNoDifference(rest.positions, [50, 50, 50])
    }

    @Test(arguments: [(40, nil), (0, 1)] as [(Int, Int?)]) func anImpulseLeavesAGestureItsHoldAndEndsItsPositionOnlyByMovingIt(travel: Int, position: Int?) {
        let began = scroll([wheel(.began, at: 1)], from: 0).sequence
        let held = began.receiving(wheel([], at: 1.01), position: 1, advance: { $0 + travel }, finalize: \.self)?.sequence ?? began
        expectNoDifference(held.pendingPosition, position)
        #expect(held.isDirect)
    }

    @Test(arguments: [wheel(.began, at: 1, delta: 0), WheelSample(delta: -5, isPrecise: true, isOnAxis: false, phase: .began, timestamp: .seconds(1))])
    func aScrollAcrossTheAxisOrWithoutMotionIsLeftToOthers(sample: WheelSample) {
        let step = WheelSequence<Int>.idle.receiving(sample, position: 0, advance: { $0 + 1 }, finalize: { $0 * 10 })
        #expect(step == nil)
    }

    // --- [SNAPPING]

    @Test(
        arguments: [
            (.detents([0, 120, 300], magneticThreshold: 25), 95, 120), (.detents([0, 120, 300], magneticThreshold: 25), 94, 94), (.detents([0, 120, 300]), 94, 120), (.stride(80, offset: 10), 129, 90),
            (.stride(80, offset: 10), 131, 170), (.magneticEdges(threshold: 30), 30, 0), (.magneticEdges(threshold: 30), 31, 31), (.magneticEdges(threshold: 30), 370, 400)
        ] as [(ScrollSnapSolver.Mode, CGFloat, CGFloat)]) func aScrollLetGoAtRestSnapsToTheNearestStopInReach(mode: ScrollSnapSolver.Mode, offset: CGFloat, target: CGFloat)
    { expectNoDifference(ScrollSnapSolver(mode: mode).resolveTarget(proposedOffset: offset, velocity: 0, containerLength: 200, contentLength: 600), target) }

    @Test(arguments: [(0, 100, 0), (0, 1_000, 300), (300, -1_000, 0)] as [(CGFloat, CGFloat, CGFloat)]) func aThrowCarriesAScrollToTheStopNearWhereItEnds(
        offset: CGFloat, velocity: CGFloat, target: CGFloat
    ) {
        let solver = ScrollSnapSolver(mode: .detents([0, 300], magneticThreshold: 25))
        expectNoDifference(solver.resolveTarget(proposedOffset: offset, velocity: velocity, containerLength: 200, contentLength: 600), target)
    }

    @Test func everyStopLiesInsideTheContent() async {
        let modes: [ScrollSnapSolver.Mode] = [.detents([-500, 90, 9_000]), .stride(70, offset: -30), .magneticEdges(threshold: 50)]
        await propertyCheck(
            input: Gen.double(in: -5_000...5_000), Gen.double(in: -20_000...20_000), Gen.double(in: 1...1_000), Gen.double(in: 0...3_000),
            perform: { offset, velocity, container, content in
                let targets = modes.map { mode in ScrollSnapSolver(mode: mode).resolveTarget(proposedOffset: offset, velocity: velocity, containerLength: container, contentLength: content) }
                let end = CGFloat(max(0, content - container))
                expectNoDifference(targets.filter { target in !(0...end).contains(target) }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(-200, false, 0), (-200, true, -100), (120, true, 120), (400, false, 200), (400, true, 300), (.nan, true, 0)] as [(CGFloat, Bool, CGFloat)])
    func aPullPastTheContentStretchesOnlyWhereItMay(pull: CGFloat, isElastic: Bool, offset: CGFloat) {
        expectNoDifference(RubberBand(resistance: 1).clampedOffset(for: pull, viewportLength: 200, contentLength: 400, allowsElasticity: isElastic), offset)
    }

    // --- [LOADING]

    @MainActor @Test(.timeLimit(.minutes(1))) func aPageKeepsLoadingWhenAPersonLeavesTheEnd() async throws {
        let feed = Feed()
        let host = feed.host()
        var requests = feed.loads.calls.makeAsyncIterator()
        let page = try #require(await requests.next())
        try #require(page.input == 1)
        try #require(feed.loading == 1)
        try #require(await Observations { feed.isNearEnd == true }.contains(true))
        feed.length += feed.screens * host.bounds.height
        host.layoutSubtreeIfNeeded()
        try #require(await Observations { feed.isNearEnd == false }.contains(true))
        host.layoutSubtreeIfNeeded()
        try #require(feed.loading == page.input)
        page.answer(10)
        try #require(await Observations { feed.loading == nil }.contains(true))
        withExtendedLifetime(host) { #expect(feed.pages == [10]) }
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func aPageOfTheListBeforeARefreshIsDropped() async throws {
        let feed = Feed()
        let host = feed.host()
        var requests = feed.loads.calls.makeAsyncIterator()
        let old = try #require(await requests.next())
        feed.next = 2
        host.layoutSubtreeIfNeeded()
        let new = try #require(await requests.next())
        #expect(old.input == 1)
        #expect(new.input == 2)
        old.answer(10)
        new.answer(20)
        try #require(await Observations { feed.loading == nil }.contains(true))
        withExtendedLifetime(host) { #expect(feed.pages == [20]) }
    }

    // --- [EDGES]

    @Test(arguments: [(600, -52, 0, 0), (600, -112, 60, 0), (600, 320, 0, 0), (600, 350, 0, 30), (100, -52, 0, 0), (100, -72, 20, 0), (100, -32, 0, 20)] as [(CGFloat, CGFloat, CGFloat, CGFloat)])
    func aPullIsMeasuredFromWhereThePageRestsUnderItsBars(height: CGFloat, offset: CGFloat, top: CGFloat, bottom: CGFloat) {
        let geometry = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: offset), contentSize: CGSize(width: 200, height: height), contentInsets: EdgeInsets(top: 52, leading: 0, bottom: 20, trailing: 0),
            containerSize: CGSize(width: 200, height: 300))
        #expect([geometry.overscroll(past: .top), geometry.overscroll(past: .bottom)] == [top, bottom])
    }

    @Test(
        arguments: [
            (.top, .leftToRight, 3.5, true), (.top, .leftToRight, 3.4, false), (.bottom, .leftToRight, 0.5, true), (.bottom, .leftToRight, 0.4, false), (.bottom, .leftToRight, .infinity, true),
            (.leading, .leftToRight, 0.25, true), (.leading, .rightToLeft, 2.7, false), (.trailing, .rightToLeft, 0.25, true), (.trailing, .leftToRight, 2.7, false)
        ] as [(Edge, LayoutDirection, CGFloat, Bool)]) func anEndIsNearWithinThatManyScreens(edge: Edge, direction: LayoutDirection, screens: CGFloat, isNear: Bool)
    {
        let geometry = ScrollGeometry(contentOffset: CGPoint(x: 25, y: 350), contentSize: CGSize(width: 400, height: 500), contentInsets: EdgeInsets(), containerSize: CGSize(width: 100, height: 100))
        #expect(geometry.isNear(edge, within: screens, layoutDirection: direction) == isNear)
    }

    @Test func aListWithoutASizeIsNearNoEnd() {
        let geometry = ScrollGeometry(contentOffset: .zero, contentSize: .zero, contentInsets: EdgeInsets(), containerSize: .zero)
        #expect(!Edge.allCases.contains { edge in geometry.isNear(edge, within: .infinity) })
    }

    // --- [REQUESTS]

    @MainActor @Test func theNewestRequestToScrollIsAnsweredOnce() {
        let session = EditorSession(document: EditorDocument("one"))
        [EditorSession.ScrollTarget.top, .bottom].forEach { target in session.scroll(to: target) }
        expectNoDifference([session.takeScroll()?.target, session.takeScroll()?.target], [.bottom, nil])
    }

    @MainActor @Test(arguments: [(CGPoint(x: 0, y: 100), CGPoint(x: 0, y: 100)), (CGPoint(x: -20, y: 600), CGPoint(x: 0, y: 280))]) func aRequestPastTheTextStopsAtItsEnd(
        requested: CGPoint, reached: CGPoint
    ) {
        let editor = editor()
        editor.scrollView.scroll(to: .point(requested), motion: .instant)
        expectNoDifference(editor.scrollView.contentView.bounds.origin, reached)
    }

    // --- [GUTTER]

    @MainActor @Test(arguments: [(false, 0, 40), (true, 260, 0)] as [(Bool, CGFloat, CGFloat)]) func theGutterTakesTheLeadingSideAndTheTextTheRest(isRightToLeft: Bool, gutter: CGFloat, text: CGFloat)
    {
        let editor = editor(isRightToLeft: isRightToLeft)
        expectNoDifference(editor.scrollView.leadingGutterView?.frame, CGRect(x: gutter, y: 0, width: 40, height: 220))
        expectNoDifference(editor.scrollView.contentView.frame, CGRect(x: text, y: 0, width: 260, height: 220))
    }

    @MainActor @Test func layoutKeepsThePlaceInTheText() {
        let editor = editor()
        editor.scrollView.contentView.scroll(to: CGPoint(x: 0, y: 100))
        editor.scrollView.tile()
        expectNoDifference(editor.scrollView.contentView.bounds.origin, CGPoint(x: 0, y: 100))
    }
}
