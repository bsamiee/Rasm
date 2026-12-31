internal import AppKit
private import CasePathsCore
internal import Desktop
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct InlineOverlay: View {
    private let presentation: Overlay.Presentation
    private let isVisible: Bool

    public init(_ presentation: Overlay.Presentation) { self.init(presentation, isVisible: true) }
    init(_ presentation: Overlay.Presentation, isVisible: Bool) { (self.presentation, self.isVisible) = (presentation, isVisible) }

    public var body: some View {
        let (id, controller) = (presentation.id, presentation.controller)
        let isExposed = isVisible && presentation.exposure.isVisible && presentation.phase.isLive
        let isInteractive = isExposed && presentation.exposure.acceptsInput && presentation.overlay.interaction.acceptsInput
        OverlayBody(presentation: presentation, isInteractive: isInteractive).disabled(!isInteractive).allowsHitTesting(isInteractive).accessibilityHidden(!isExposed).accessibilityElement(
            children: .contain
        ).accessibilityAction(.escape) { controller?.escape(id) }.onHoverIntent { controller?.send(.hovered(id, $0 && isInteractive)) }
    }
}

struct OverlayBody: View {
    @Environment(\.theme) private var theme

    let presentation: Overlay.Presentation
    let isInteractive: Bool

    var body: some View {
        let overlay = presentation.overlay
        let isDismissible = isInteractive && overlay.allowsInteractiveDismissal && presentation.phase.confirmingClose == nil
        let taps = overlay.dismissingTaps ?? 0
        let tapped = TapGesture(count: max(1, taps)).onEnded { presentation.dismiss(.gesture) }
        FittedLayout(maxWidth: overlay.maxWidth, maxHeight: overlay.maxHeight) {
            OverlayContents(content: presentation.content).overlay(alignment: overlay.escapeHintAlignment) {
                if presentation.isEscapeArmed {
                    Text(overlay.escapeHint).textRole(.caption).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(
                        overlay.escapeHintSurface, in: theme.surfaceShape(.pill)
                    ).padding(theme.spacing.sm).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }.modifier(SwipeModifier(swipe: overlay.swipe ?? Overlay.Swipe(toward: []), isEnabled: isDismissible && overlay.swipe != nil) { presentation.dismiss(.gesture) }).background {
            Color.clear.contentShape(.rect).allowsHitTesting(isDismissible && taps > 0).accessibilityHidden(true)
        }.gesture(tapped, isEnabled: isDismissible && taps == 1).simultaneousGesture(tapped, isEnabled: isDismissible && taps > 1).environment(\.overlayPresentation, presentation)
    }
}

private struct OverlayContents: View {
    let content: OverlayContent

    var body: some View { content.view() }
}

private struct SwipeModifier: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @GestureState private var pull = CGSize.zero
    @State private var wheel = (axis: Axis.vertical, sequence: WheelSequence<CGFloat>.idle)

    let swipe: Overlay.Swipe
    let isEnabled: Bool
    let dismiss: @MainActor () -> Void

    func body(content: Content) -> some View {
        let scrolled = CGSize(along: wheel.axis, by: wheel.sequence.pendingPosition ?? 0)
        let offset = isEnabled ? swipe.shift(for: pull == .zero ? scrolled : pull, layoutDirection: layoutDirection) : .zero
        content.offset(offset).transaction(value: offset == .zero) { transaction in
            transaction.animation = offset == .zero && !transaction.disablesAnimations ? theme.motion.animation(swipe.rebound, policy: motionPolicy, fallback: .cut) : nil
        }.gesture(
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Swipe {
    func receiving(_ sample: WheelSample, along axis: Axis, after wheel: WheelSequence<CGFloat>, layoutDirection: LayoutDirection) -> (wheel: WheelSequence<CGFloat>, dismisses: Bool, isConsumed: Bool)
    {
        let next = wheel.declines(sample) ? nil : wheel.receiving(sample, position: wheel.pendingPosition ?? 0, advance: { (sample.startsSequence ? 0 : $0) + sample.delta }, finalize: { $0 })
        let travel = CGSize(along: axis, by: next?.position ?? 0)
        let isThrown = next?.consumed == true && !sample.isMomentum && !sample.phase.contains(.cancelled) && dismisses(at: travel, layoutDirection: layoutDirection)
        let continuing = next?.sequence ?? wheel
        return (isThrown || !continuing.isDirect ? .idle : continuing, isThrown, next?.consumed == true)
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
