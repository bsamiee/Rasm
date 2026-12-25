internal import AppKit
internal import CustomDump
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ScrollingTests {
    @Test func wheelSequenceTracksDirectHandoffMomentumAndCancellation() {
        let sequence = WheelSequence<Int>.idle
        let began = WheelSample(delta: -12, isPrecise: true, phase: .began, timestamp: 1.0)
        let step1 = sequence.receiving(began, position: 0, advance: { pos in pos + 1 }, finalize: { pos in pos })
        expectNoDifference(step1?.position, 1)
        expectNoDifference(step1?.consumed, true)

        let ended = WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.02)
        let step2 = step1?.sequence.receiving(ended, position: 1, advance: { pos in pos + 1 }, finalize: { pos in pos * 10 })
        expectNoDifference(step2?.sequence.pendingSnap != nil, true)

        let momentum = WheelSample(delta: -6, isPrecise: true, phase: .began, isMomentum: true, timestamp: 1.05)
        let step3 = step2?.sequence.receiving(momentum, position: 1, advance: { pos in pos + 1 }, finalize: { pos in pos * 10 })
        expectNoDifference(step3?.position, 2)

        let momentumEnd = WheelSample(delta: 0, isPrecise: true, phase: .ended, isMomentum: true, timestamp: 1.10)
        let step4 = step3?.sequence.receiving(momentumEnd, position: 2, advance: { pos in pos }, finalize: { pos in pos * 10 })
        expectNoDifference(step4?.sequence, .idle)
        expectNoDifference(step4?.position, 20)

        let mayBegin = WheelSample(delta: -5, isPrecise: true, phase: .mayBegin, timestamp: 2.0)
        expectNoDifference(mayBegin.startsSequence, false)
        let ignoredMayBegin = sequence.receiving(mayBegin, position: 0, advance: { pos in pos + 1 }, finalize: { pos in pos })
        #expect(ignoredMayBegin == nil)
    }

    @Test func scrollSnapSolverAndOverscrollProjectionResolveDetentsAndEdges() {
        let detentSolver = ScrollSnapSolver(mode: .detents([0, 120, 300], magneticThreshold: 25))
        expectNoDifference(detentSolver.resolveTarget(proposedOffset: 105, velocity: 0, containerLength: 200, contentLength: 600), 120)
        expectNoDifference(detentSolver.resolveTarget(proposedOffset: 50, velocity: 0, containerLength: 200, contentLength: 600), 50)

        let strideSolver = ScrollSnapSolver(mode: .stride(80, offset: 10))
        expectNoDifference(strideSolver.resolveTarget(proposedOffset: 175, velocity: 0, containerLength: 200, contentLength: 600), 170)

        let edgeSolver = ScrollSnapSolver(mode: .magneticEdges(threshold: 30))
        expectNoDifference(edgeSolver.resolveTarget(proposedOffset: 20, velocity: 0, containerLength: 200, contentLength: 500), 0)
        expectNoDifference(edgeSolver.resolveTarget(proposedOffset: 280, velocity: 0, containerLength: 200, contentLength: 500), 300)

        let projection = RubberBand.standard
        expectNoDifference(projection.clampedOffset(for: -40, viewportLength: 200, contentLength: 400, allowsElasticity: false), 0)
        let rubber = projection.clampedOffset(for: -40, viewportLength: 200, contentLength: 400, allowsElasticity: true)
        #expect(rubber < 0 && rubber > -40)
        expectNoDifference(projection.clampedOffset(for: 20, viewportLength: .nan, contentLength: 400, allowsElasticity: false), 0)
    }

    private func nearItsEnd() -> ScrollPrefetchState<Int, String> {
        var state = ScrollPrefetchState<Int, String>()
        state.setNear(true, edge: .bottom, attachment: 0)
        return state
    }

    @Test func aPageIsLoadedOnce() throws {
        var state = nearItsEnd()
        let page = try #require(state.candidate(generation: 1, cursor: "page-2", isLoading: false))
        let begins = [state.canBegin(page, current: page, isLoading: false), state.canBegin(page, current: page, isLoading: false)]
        #expect(begins == [true, false])
        let isApplied = state.complete(page, current: page, succeeded: true)
        #expect(isApplied)
        expectNoDifference(state.candidate(generation: 1, cursor: "page-2", isLoading: false), nil)
    }

    @Test func anAnswerToTheListBeforeARefreshIsDropped() throws {
        var state = nearItsEnd()
        let old = try #require(state.candidate(generation: 1, cursor: "page-2", isLoading: false))
        _ = state.canBegin(old, current: old, isLoading: false)
        let isApplied = state.complete(old, current: state.currentRequest(generation: 2, cursor: "page-2"), succeeded: true)
        #expect(!isApplied)
        let new = try #require(state.candidate(generation: 2, cursor: "page-2", isLoading: false))
        let begins = state.canBegin(new, current: new, isLoading: false)
        #expect(begins)
    }

    @Test func aCanceledPageCanBeLoadedAgain() throws {
        var state = nearItsEnd()
        let page = try #require(state.candidate(generation: 1, cursor: "page-2", isLoading: false))
        _ = state.canBegin(page, current: page, isLoading: false)
        state.cancel(page)
        let again = try #require(state.candidate(generation: 1, cursor: "page-2", isLoading: false))
        let begins = state.canBegin(again, current: again, isLoading: false)
        #expect(begins)
    }

    @Test func aMeasurementOfAViewThatLeftIsIgnored() {
        var state = nearItsEnd()
        state.invalidateOnDisappear()
        state.setNear(true, edge: .bottom, attachment: 0)
        #expect(!state.isNear)
        state.setNearEdges([.bottom], attachment: state.attachment)
        #expect(state.isNear)
    }

    @Test func scrollProximityUsesViewportDistanceAndLogicalEdges() {
        let geometry = ScrollGeometry(contentOffset: CGPoint(x: 20, y: 350), contentSize: CGSize(width: 400, height: 500), contentInsets: EdgeInsets(), containerSize: CGSize(width: 100, height: 100))
        #expect(geometry.isNear(.leading, within: 0.25))
        #expect(!geometry.isNear(.leading, within: 0.25, layoutDirection: .rightToLeft))
        #expect(geometry.isNear(.trailing, within: 0.25, layoutDirection: .rightToLeft))
        #expect(!geometry.isNear(.bottom, within: 0.49))
        #expect(geometry.isNear(.bottom, within: 0.5))
        #expect(!geometry.isNear(.bottom, within: .infinity))
    }

    @Test func scrollTokenDeliversWriteOncePerGeneration() {
        let token = ScrollToken()
        var lastObserved: UInt64 = 0
        expectNoDifference(token.consume(lastObserved: &lastObserved)?.target, nil)

        token.scrollTo(.bottom)
        expectNoDifference(token.currentGeneration, 1)
        expectNoDifference(token.consume(lastObserved: &lastObserved)?.target, .bottom)
        expectNoDifference(lastObserved, 1)
        expectNoDifference(token.consume(lastObserved: &lastObserved)?.target, nil)
    }

    @MainActor @Test func editorRetilingPreservesGutterAndClampedScrollPosition() {
        let controller = EditorTextController()
        let scrollView = controller.scrollView
        scrollView.frame = CGRect(x: 0, y: 0, width: 300, height: 220)
        let gutter = NSHostingView(rootView: Color.clear.frame(width: 40, height: 220))
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 260, height: 500))
        scrollView.leadingGutterView = gutter
        scrollView.documentView = document
        scrollView.tile()

        let clip = scrollView.contentView
        expectNoDifference(clip.frame, CGRect(x: 40, y: 0, width: 260, height: 220))
        clip.scroll(to: .zero)
        scrollView.reflectScrolledClipView(clip)
        expectNoDifference(clip.bounds.origin, .zero)
        let bottom = CGPoint(x: 0, y: 280)
        let token = ScrollToken()
        scrollView.attachToken(token)
        token.scrollTo(.point(CGPoint(x: -20, y: 600)))
        scrollView.attachToken(token)
        expectNoDifference(clip.bounds.origin, bottom)

        scrollView.tile()
        scrollView.tile()
        expectNoDifference(clip.bounds.origin, bottom)
        expectNoDifference(clip.frame.minX, gutter.frame.maxX)
    }
}
