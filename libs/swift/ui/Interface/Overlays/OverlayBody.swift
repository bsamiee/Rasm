internal import AppKit
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct OverlayBody: View {
    @Environment(\.theme) private var theme

    let presentation: Overlay.Presentation
    let isInteractive: Bool

    var body: some View {
        let overlay = presentation.overlay
        let isDismissible = isInteractive && overlay.allowsInteractiveDismissal
        let taps = overlay.dismissingTaps ?? 0
        let tapped = TapGesture(count: max(1, taps)).onEnded { presentation.dismiss(.gesture) }
        FittedLayout(maxWidth: overlay.maxWidth, maxHeight: overlay.maxHeight) {
            presentation.content.view().overlay(alignment: .bottom) {
                Text("Press Escape again to dismiss", bundle: .module).font(theme.typography.caption).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(
                    .panel, in: Capsule()
                ).padding(.bottom, theme.spacing.sm).opacity(presentation.isEscapeArmed ? 1 : 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.modifier(SwipeModifier(swipe: overlay.swipe ?? Overlay.Swipe(toward: []), isEnabled: isDismissible && overlay.swipe != nil) { presentation.dismiss(.gesture) }).background {
            Color.clear.contentShape(.rect).allowsHitTesting(taps > 0).accessibilityHidden(true)
        }.gesture(tapped, isEnabled: isDismissible && taps == 1).simultaneousGesture(tapped, isEnabled: isDismissible && taps > 1).environment(\.overlayPresentation, presentation)
    }
}

private struct SwipeModifier: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState(resetTransaction: Transaction(animation: .snappy)) private var pull = CGSize.zero
    @State private var wheel = WheelSequence<CGFloat>.idle

    let swipe: Overlay.Swipe
    let isEnabled: Bool
    let dismiss: @MainActor () -> Void

    func body(content: Content) -> some View {
        let scrolled = wheel.pendingPosition ?? 0
        let scroll = swipe.axis == .vertical ? CGSize(width: 0, height: scrolled) : CGSize(width: scrolled, height: 0)
        content.offset(swipe.shift(for: pull == .zero ? scroll : pull, layoutDirection: layoutDirection)).gesture(
            DragGesture(minimumDistance: swipe.minimumDistance).updating($pull) { value, pull, _ in pull = value.translation }.onEnded { value in
                (swipe.dismisses(at: value.predictedEndTranslation, layoutDirection: layoutDirection) ? dismiss : nil)?()
            }, isEnabled: isEnabled
        ).onRoutedWheel { delivery in
            switch delivery {
            case .packet(let packet, _, _, let onset) where isEnabled: return receive(WheelSample(packet, axis: swipe.axis, startsSequence: onset != nil))
            case .packet, .interrupted:
                wheel = .idle
                return false
            }
        }.onChange(of: isEnabled) { wheel = .idle }
    }

    private func receive(_ sample: WheelSample) -> Bool {
        let step = swipe.receiving(sample, after: wheel, layoutDirection: layoutDirection)
        wheel = step.wheel
        switch step.dismisses {
        case true: dismiss()
        case false: break
        }
        return step.isConsumed
    }
}

public struct InlineOverlay: View {
    private let presentation: Overlay.Presentation

    public init(_ presentation: Overlay.Presentation) { self.presentation = presentation }

    public var body: some View {
        let acceptsInput = presentation.overlay.interaction.acceptsInput
        let isInteractive = acceptsInput && presentation.phase.isLive
        OverlayBody(presentation: presentation, isInteractive: isInteractive).disabled(acceptsInput && !presentation.phase.isLive).accessibilityElement(children: .contain).accessibilityAction(.escape)
        { presentation.controller?.escape(presentation.id) }.onHoverIntent { presentation.controller?.hover($0 && isInteractive, over: presentation.id) }
    }
}

struct OverlayPanelContent: View {
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.renderActivity) private var renderActivity

    let presentation: Overlay.Presentation
    weak var controller: OverlayController?

    var body: some View {
        let isVisible = windowObserver.map { $0.isVisible && !$0.isOccluded } == true
        let acceptsInput = presentation.overlay.interaction.acceptsInput
        let isInteractive = isVisible && acceptsInput && presentation.phase.isLive
        let exposure: OverlaySchedule.Exposure = isVisible ? .visible(acceptsInput: acceptsInput, activity: renderActivity) : .hidden
        OverlayBody(presentation: presentation, isInteractive: isInteractive).disabled(acceptsInput && !presentation.phase.isLive).accessibilityHidden(!isVisible).accessibilityAction(.escape) {
            controller?.escape(presentation.id)
        }.onChange(of: windowObserver?.isKey) { controller?.disarmEscape(presentation.id) }.onChange(of: exposure, initial: true) { _, next in controller?.expose(next, panel: presentation.id) }
            .onHoverIntent { controller?.hover($0 && isInteractive, over: presentation.id) }.suppressesPointerHover(!isInteractive)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Swipe {
    func receiving(_ sample: WheelSample, after wheel: WheelSequence<CGFloat>, layoutDirection: LayoutDirection) -> (wheel: WheelSequence<CGFloat>, dismisses: Bool, isConsumed: Bool) {
        let next = wheel.receiving(sample, position: wheel.pendingPosition ?? 0, advance: { (sample.startsSequence ? 0 : $0) + sample.delta }, finalize: { _ in 0 })
        let travel = next.map { axis == .vertical ? CGSize(width: 0, height: $0.position) : CGSize(width: $0.position, height: 0) } ?? .zero
        let isThrown = dismisses(at: travel, layoutDirection: layoutDirection)
        return (isThrown ? .idle : next?.sequence ?? wheel, isThrown, isThrown || next?.consumed == true)
    }

    var axis: Axis { edges.isDisjoint(with: .vertical) ? .horizontal : .vertical }

    fileprivate func shift(for translation: CGSize, layoutDirection: LayoutDirection) -> CGSize {
        let (left, right): (Edge.Set, Edge.Set) = layoutDirection == .rightToLeft ? (.trailing, .leading) : (.leading, .trailing)
        return CGSize(width: follow(translation.width, below: left, above: right), height: follow(translation.height, below: .top, above: .bottom))
    }

    private func follow(_ length: CGFloat, below: Edge.Set, above: Edge.Set) -> CGFloat {
        edges.contains(length < 0 ? below : above) ? length : edges.isDisjoint(with: below.union(above)) ? 0 : CGFloat(RubberBand.standard.offset(for: length, dimension: distance))
    }
}
