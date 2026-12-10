import AppKit
import Appearance
import CustomDump
import Interaction
import SwiftUI
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ScrollingTests {
    @Test
    func wheelSequenceTracksDirectHandoffMomentumAndCancellation() {
        let sequence = WheelSequence<Int>.idle
        let began = WheelSample(delta: -12, isPrecise: true, phase: .began, timestamp: 1.0)
        let step1 = sequence.receiving(began, position: 0, advance: { pos in pos + 1 }, settle: { pos in pos })
        expectNoDifference(step1?.position, 1)
        expectNoDifference(step1?.consumed, true)

        let ended = WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.02)
        let step2 = step1?.sequence.receiving(ended, position: 1, advance: { pos in pos + 1 }, settle: { pos in pos * 10 })
        expectNoDifference(step2?.sequence.pendingSnap != nil, true)

        let momentum = WheelSample(delta: -6, isPrecise: true, phase: .began, isMomentum: true, timestamp: 1.05)
        let step3 = step2?.sequence.receiving(momentum, position: 1, advance: { pos in pos + 1 }, settle: { pos in pos * 10 })
        expectNoDifference(step3?.position, 2)

        let momentumEnd = WheelSample(delta: 0, isPrecise: true, phase: .ended, isMomentum: true, timestamp: 1.10)
        let step4 = step3?.sequence.receiving(momentumEnd, position: 2, advance: { pos in pos }, settle: { pos in pos * 10 })
        expectNoDifference(step4?.sequence, .idle)
        expectNoDifference(step4?.position, 20)

        let mayBegin = WheelSample(delta: -5, isPrecise: true, phase: .mayBegin, timestamp: 2.0)
        expectNoDifference(mayBegin.startsSequence, false)
        let ignoredMayBegin = sequence.receiving(mayBegin, position: 0, advance: { pos in pos + 1 }, settle: { pos in pos })
        let isMayBeginIgnored = ignoredMayBegin == nil
        #expect(isMayBeginIgnored)
    }

    @Test
    func unboundedScrollPositionAccumulatesFractionsAndSnaps() {
        var position = UnboundedScrollPosition(page: 0)
        position.advance(by: 0.4)
        expectNoDifference(position.page, 0)
        position.advance(by: 0.2)
        expectNoDifference(position.page, 1)
        position.snap()
        expectNoDifference(position.fraction, 0)
        position.advance(by: -0.4)
        expectNoDifference(position.page, 1)
        position.advance(by: -0.1)
        expectNoDifference(position.page, 0)
        expectNoDifference(position.fraction, 0.5)
    }

    @Test
    func scrollSnapSolverAndOverscrollProjectionResolveDetentsAndEdges() {
        let detentSolver = ScrollSnapSolver(mode: .detents([0, 120, 300], magneticThreshold: 25))
        expectNoDifference(detentSolver.resolveTarget(proposedOffset: 105, velocity: 0, containerLength: 200, contentLength: 600), 120)
        expectNoDifference(detentSolver.resolveTarget(proposedOffset: 50, velocity: 0, containerLength: 200, contentLength: 600), 50)

        let strideSolver = ScrollSnapSolver(mode: .stride(80, offset: 10))
        expectNoDifference(strideSolver.resolveTarget(proposedOffset: 175, velocity: 0, containerLength: 200, contentLength: 600), 170)

        let edgeSolver = ScrollSnapSolver(mode: .magneticEdges(threshold: 30))
        expectNoDifference(edgeSolver.resolveTarget(proposedOffset: 20, velocity: 0, containerLength: 200, contentLength: 500), 0)
        expectNoDifference(edgeSolver.resolveTarget(proposedOffset: 280, velocity: 0, containerLength: 200, contentLength: 500), 300)

        let projection = ScrollOverscrollProjection()
        expectNoDifference(projection.clampedOffset(for: -40, viewportLength: 200, contentLength: 400, allowsElasticity: false), 0)
        let rubber = projection.clampedOffset(for: -40, viewportLength: 200, contentLength: 400, allowsElasticity: true)
        #expect(rubber < 0 && rubber > -40)
        expectNoDifference(projection.clampedOffset(for: 20, viewportLength: .nan, contentLength: 400, allowsElasticity: false), 0)
    }

    @Test
    func scrollPrefetchStateIsolatesGenerationsAndPreventsDuplicateFlights() throws {
        var state = ScrollPrefetchState<Int, String>()
        state.setNear(true, edge: .bottom, attachment: 0)
        #expect(state.isNear)

        let req1 = try #require(state.candidate(generation: 1, cursor: "page-2", isLoading: false))
        expectNoDifference(req1.cursor, "page-2")
        let canBegin1 = state.canBegin(req1, current: req1, isLoading: false)
        #expect(canBegin1)

        let duplicate = state.candidate(generation: 1, cursor: "page-2", isLoading: false)
        expectNoDifference(duplicate, req1)
        let canBeginDuplicate = state.canBegin(req1, current: req1, isLoading: false)
        #expect(!canBeginDuplicate)

        let staleComplete = state.complete(req1, current: state.currentRequest(generation: 2, cursor: "page-2"), succeeded: true)
        #expect(!staleComplete)

        let req2 = try #require(state.candidate(generation: 2, cursor: "page-2", isLoading: false))
        let canBegin2 = state.canBegin(req2, current: req2, isLoading: false)
        let didComplete2 = state.complete(req2, current: req2, succeeded: true)
        #expect(canBegin2)
        #expect(didComplete2)
        expectNoDifference(state.candidate(generation: 2, cursor: "page-2", isLoading: false), nil)

        state.invalidateOnDisappear()
        state.setNear(true, edge: .bottom, attachment: 0)
        #expect(!state.isNear)

        state.setNearEdges([.bottom], attachment: state.attachment)
        let inflight = try #require(state.candidate(generation: 3, cursor: "page-3", isLoading: false))
        let beganInflight = state.canBegin(inflight, current: inflight, isLoading: false)
        #expect(beganInflight)
        state.cancel(inflight)
        let retry = try #require(state.candidate(generation: 3, cursor: "page-3", isLoading: false))
        let beganRetry = state.canBegin(retry, current: retry, isLoading: false)
        #expect(beganRetry)
    }

    @Test
    func scrollHostLayoutHandlesOppositeEdgeOverlayNoSlotClampingAndResizeAnchor() {
        expectNoDifference(
            ScrollHostLayout.effectiveVerticalScrollerSide(edge: .opposite, layoutDirection: .leftToRight),
            .leading,
        )
        expectNoDifference(
            ScrollHostLayout.effectiveVerticalScrollerSide(edge: .opposite, layoutDirection: .rightToLeft),
            .trailing,
        )

        let bounds = CGRect(x: 0, y: 0, width: 300, height: 200)
        let overlayLayout = ScrollHostLayout.clipFrame(
            in: bounds,
            insets: NSEdgeInsets(top: 10, left: 20, bottom: 0, right: 0),
            scrollerWidth: 15,
            scrollerChrome: .overlayNoSlot,
            scrollerEdge: .opposite,
            layoutDirection: .leftToRight,
            hasVerticalScroller: true,
            hasHorizontalScroller: false,
            indicatorInsets: NSEdgeInsets(),
        )
        expectNoDifference(overlayLayout.clipFrame, CGRect(x: 20, y: 10, width: 280, height: 190))
        expectNoDifference(overlayLayout.verticalScrollerFrame, CGRect(x: 20, y: 10, width: 15, height: 190))

        let systemLayout = ScrollHostLayout.clipFrame(
            in: bounds,
            insets: NSEdgeInsets(),
            scrollerWidth: 15,
            scrollerChrome: .system,
            scrollerEdge: .opposite,
            layoutDirection: .leftToRight,
            hasVerticalScroller: true,
            hasHorizontalScroller: false,
            indicatorInsets: NSEdgeInsets(),
        )
        expectNoDifference(systemLayout.clipFrame, CGRect(x: 15, y: 0, width: 285, height: 200))

        expectNoDifference(ScrollHostLayout.fittedHeight(contentHeight: 400, maximumHeight: 240, verticalInsets: 16), 240)
        expectNoDifference(ScrollHostLayout.fittedHeight(contentHeight: 120, maximumHeight: 240, verticalInsets: 16), 136)

        let clamped = ScrollHostLayout.clampedBoundsRect(
            CGRect(x: -20, y: 500, width: 100, height: 100),
            documentSize: CGSize(width: 200, height: 300),
            elasticity: .clamped,
        )
        expectNoDifference(clamped, CGRect(x: 0, y: 200, width: 100, height: 100))

        let anchor = ScrollHostLayout.normalizedAnchor(
            origin: CGPoint(x: 50, y: 150),
            contentSize: CGSize(width: 200, height: 400),
            viewportSize: CGSize(width: 100, height: 100),
        )
        expectNoDifference(anchor, CGPoint(x: 0.5, y: 0.5))
        let restored = ScrollHostLayout.restoredOrigin(
            anchor: anchor,
            contentSize: CGSize(width: 400, height: 600),
            viewportSize: CGSize(width: 100, height: 100),
        )
        expectNoDifference(restored, CGPoint(x: 150, y: 250))
    }

    @Test
    func scrollTokenDeliversWriteOncePerGeneration() {
        let token = ScrollToken()
        var lastObserved: UInt64 = 0
        expectNoDifference(token.consume(lastObserved: &lastObserved), nil)

        token.scrollTo(.bottom)
        expectNoDifference(token.currentGeneration, 1)
        expectNoDifference(token.consume(lastObserved: &lastObserved), .bottom)
        expectNoDifference(lastObserved, 1)
        expectNoDifference(token.consume(lastObserved: &lastObserved), nil)
    }

    @Test
    func scrollChromeValueConfigValidatesFittedSizingAndPalette() {
        let style = ScrollViewportStyle.fitted(maxHeight: -10, scrollerChrome: .overlayNoSlot, elasticity: .clamped)
        expectNoDifference(style.sizing.fitsContent, true)
        expectNoDifference(style.sizing.maxHeight, nil)

        let palette = ScrollerPalette(theme: .default, colorScheme: .dark, contrast: .increased)
        #expect(palette.knob != palette.track)
    }

    @MainActor
    @Test
    func nativeScrollViewPreventsTileDriftAndSupportsFittedClampedAndAccessoryModes() async {
        final class IntrinsicDocumentView: NSView {
            var intrinsicSize: NSSize
            init(intrinsicSize: NSSize) {
                self.intrinsicSize = intrinsicSize
                super.init(frame: CGRect(origin: .zero, size: intrinsicSize))
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) { nil }

            override var fittingSize: NSSize { intrinsicSize }
        }

        final class AccessoryView: NSView {
            var fixedSize: NSSize
            init(size: NSSize) {
                fixedSize = size
                super.init(frame: CGRect(origin: .zero, size: size))
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) { nil }

            override var fittingSize: NSSize { fixedSize }
        }

        let style = ScrollViewportStyle(
            scrollerChrome: .overlayNoSlot,
            scrollerEdge: .opposite,
            elasticity: .clamped,
            sizing: .fitted(maxHeight: 220),
            axes: .vertical,
            floatingAccessories: [.leadingGutter, .topHeader],
        )
        let scrollView = NativeScrollView(style: style)
        scrollView.frame = CGRect(x: 0, y: 0, width: 300, height: 220)
        scrollView.leadingAccessoryView = AccessoryView(size: NSSize(width: 40, height: 200))
        scrollView.topAccessoryView = AccessoryView(size: NSSize(width: 300, height: 30))

        let document = IntrinsicDocumentView(intrinsicSize: NSSize(width: 260, height: 500))
        scrollView.documentView = document
        scrollView.tile()

        expectNoDifference(scrollView.insetClipView.frame, CGRect(x: 40, y: 30, width: 260, height: 190))
        expectNoDifference(scrollView.intrinsicContentSize.height, 220)

        let maxScrollY: CGFloat = 500 - 190
        scrollView.insetClipView.scroll(to: CGPoint(x: 0, y: maxScrollY))
        scrollView.reflectScrolledClipView(scrollView.insetClipView)
        scrollView.tile()
        scrollView.tile()
        expectNoDifference(scrollView.insetClipView.bounds.origin.y, maxScrollY)

        let clampedNeg = scrollView.insetClipView.constrainBoundsRect(CGRect(x: -10, y: -30, width: 260, height: 190))
        expectNoDifference(clampedNeg.origin, .zero)

        let token = ScrollToken()
        scrollView.attachToken(token)
        token.scrollTo(.top)
        await Task.yield()
        await Task.yield()
        expectNoDifference(scrollView.insetClipView.bounds.origin.y, 0)
    }
}
