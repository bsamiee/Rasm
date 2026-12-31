internal import AppKit
internal import Desktop
internal import Pointer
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
                Text(.pressEscapeAgainToDismiss).font(theme.typography.caption).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(.panel, in: Capsule()).padding(
                    .bottom, theme.spacing.sm
                ).opacity(presentation.isEscapeArmed ? 1 : 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.modifier(SwipeModifier(swipe: overlay.swipe ?? Overlay.Swipe(toward: []), isEnabled: isDismissible && overlay.swipe != nil) { presentation.dismiss(.gesture) }).background {
            Color.clear.contentShape(.rect).allowsHitTesting(taps > 0).accessibilityHidden(true)
        }.gesture(tapped, isEnabled: isDismissible && taps == 1).simultaneousGesture(tapped, isEnabled: isDismissible && taps > 1).environment(\.overlayPresentation, presentation)
    }
}

private struct SwipeModifier: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState(resetTransaction: Transaction(animation: .snappy)) private var pull = CGSize.zero
    @State private var wheel = (axis: Axis.vertical, sequence: WheelSequence<CGFloat>.idle)

    let swipe: Overlay.Swipe
    let isEnabled: Bool
    let dismiss: @MainActor () -> Void

    func body(content: Content) -> some View {
        let scrolled = CGSize(along: wheel.axis, by: wheel.sequence.pendingPosition ?? 0)
        content.offset(swipe.shift(for: pull == .zero ? scrolled : pull, layoutDirection: layoutDirection)).gesture(
            DragGesture(minimumDistance: swipe.minimumDistance).updating($pull) { value, pull, _ in pull = value.translation }.onEnded { value in
                (swipe.dismisses(at: value.predictedEndTranslation, layoutDirection: layoutDirection) ? dismiss : nil)?()
            }, isEnabled: isEnabled
        ).onRoutedWheel { delivery in
            switch delivery {
            case .packet(let packet, _, _, let onset) where isEnabled:
                let axis = onset.map { _ in swipe.axis(along: packet.delta) } ?? wheel.axis
                let sample = WheelSample(packet, axis: axis, startsSequence: onset != nil)
                let step = swipe.receiving(sample, along: axis, after: wheel.sequence, layoutDirection: layoutDirection)
                wheel = (step.isConsumed ? axis : wheel.axis, step.wheel)
                (step.dismisses ? dismiss : nil)?()
                return step.isConsumed
            case .packet, .interrupted:
                wheel.sequence = .idle
                return false
            }
        }.onChange(of: isEnabled) { wheel.sequence = .idle }
    }
}

public struct InlineOverlay: View {
    private let presentation: Overlay.Presentation
    private let isVisible: Bool

    public init(_ presentation: Overlay.Presentation) { self.init(presentation, isVisible: true) }

    init(_ presentation: Overlay.Presentation, isVisible: Bool) { (self.presentation, self.isVisible) = (presentation, isVisible) }

    public var body: some View {
        let (id, controller) = (presentation.id, presentation.controller)
        let acceptsInput = presentation.overlay.interaction.acceptsInput
        let isInteractive = isVisible && acceptsInput && presentation.phase.isLive
        OverlayBody(presentation: presentation, isInteractive: isInteractive).disabled(acceptsInput && !presentation.phase.isLive).accessibilityElement(children: .contain).accessibilityAction(.escape)
        { controller?.escape(id) }.onHoverIntent { controller?.hover($0 && isInteractive, over: id) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Swipe {
    func receiving(
        _ sample: WheelSample, along axis: Axis, after wheel: WheelSequence<CGFloat>, layoutDirection: LayoutDirection
    ) -> (wheel: WheelSequence<CGFloat>, dismisses: Bool, isConsumed: Bool) {
        let next =
            wheel.declines(sample)
            ? nil : wheel.receiving(sample, position: wheel.pendingPosition ?? 0, advance: { (sample.startsSequence ? 0 : $0) + sample.delta }, finalize: { _ in 0 })
        let travel = CGSize(along: axis, by: next?.position ?? 0)
        let isThrown = dismisses(at: travel, layoutDirection: layoutDirection)
        return (isThrown ? .idle : next?.sequence ?? wheel, isThrown, isThrown || next?.consumed == true)
    }

    func axis(along delta: CGVector) -> Axis { edges.isDisjoint(with: .vertical) || !edges.isDisjoint(with: .horizontal) && abs(delta.dx) > abs(delta.dy) ? .horizontal : .vertical }

    fileprivate func shift(for translation: CGSize, layoutDirection: LayoutDirection) -> CGSize {
        let (left, right): (Edge.Set, Edge.Set) = layoutDirection == .rightToLeft ? (.trailing, .leading) : (.leading, .trailing)
        return CGSize(width: follow(translation.width, below: left, above: right), height: follow(translation.height, below: .top, above: .bottom))
    }

    private func follow(_ length: CGFloat, below: Edge.Set, above: Edge.Set) -> CGFloat {
        edges.contains(length < 0 ? below : above) ? length : edges.isDisjoint(with: below.union(above)) ? 0 : CGFloat(RubberBand.standard.offset(for: length, dimension: distance))
    }
}

extension CGSize { fileprivate init(along axis: Axis, by length: CGFloat) { self = axis == .vertical ? CGSize(width: 0, height: length) : CGSize(width: length, height: 0) } }
