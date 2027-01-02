internal import AppKit
private import CasePathsCore
internal import Desktop
internal import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct InlineOverlay: View {
    private let presentation: Overlay.Presentation
    private let isVisible: Bool

    public init(_ presentation: Overlay.Presentation, isVisible: Bool = true) { (self.presentation, self.isVisible) = (presentation, isVisible) }

    public var body: some View { OverlayBody(presentation: presentation, isVisible: isVisible).id(presentation.id) }
}

struct OverlayBody: View {
    @Environment(\.theme) private var theme
    @Environment(\.commandCenter) private var commands
    @Environment(\.overlayReadingTechnologies) private var reading
    @AccessibilityFocusState private var hasFocus: Bool
    @State private var mount = UUID()

    let presentation: Overlay.Presentation
    var isVisible = true
    var focus: (stack: FocusRestoreStack, isFront: Bool, takesKeys: Bool)?

    var body: some View {
        let (id, controller) = (presentation.id, presentation.controller)
        let overlay = presentation.overlay
        let isExposed = isVisible && presentation.exposure.isVisible && presentation.phase.isLive
        let isInteractive = isExposed && presentation.exposure.acceptsInput && overlay.interaction.acceptsInput
        let isFront = isInteractive && overlay.interaction.is(\.modal) && focus?.isFront == true
        let isHeld = isExposed ? overlay.pausesTimeoutFor.map { !$0.isDisjoint(with: reading) } : nil
        let canDismiss = overlay.interaction.acceptsInput && overlay.allowsInteractiveDismissal
        let card = content(overlay, isDismissible: isInteractive && canDismiss && presentation.phase.confirmingClose == nil)
        let element = card.background { Color.clear.contentShape(.rect).onTapGesture {}.allowsHitTesting(focus != nil && overlay.interaction.is(\.modal)).accessibilityHidden(true) }.focusTrap(
            isActive: isFront && focus?.takesKeys == true, restoreStack: focus?.stack
        ) { [commands] in commands?.mayRestoreWindowFocus ?? true }.accessibilityElement(children: .contain).accessibilityAddTraits(overlay.interaction.is(\.modal) ? .isModal : [])
            .accessibilityFocused($hasFocus).accessibilityHidden(!isExposed)
        let accessible = canDismiss ? element.accessibilityAction(.escape) { controller?.escape(id) } : element
        accessible.disabled(!isInteractive).allowsHitTesting(isInteractive).onHoverIntent { controller?.send(.hovered(id, $0 && isInteractive)) }.onChange(
            of: isFront && !reading.isEmpty, initial: true
        ) { _, front in hasFocus = front }.onChange(of: isHeld, initial: true) { _, held in presentation.holdAutomaticTimeout(held, by: mount) }.onDisappear {
            presentation.holdAutomaticTimeout(nil, by: mount)
        }.environment(\.overlayPresentation, presentation)
    }

    private func content(_ overlay: Overlay, isDismissible: Bool) -> some View {
        let taps = overlay.dismissingTaps ?? 0
        let tapped = TapGesture(count: max(1, taps)).onEnded { presentation.dismiss(.gesture) }
        let layout = FittedContent.bounded(width: overlay.maxWidth, height: overlay.maxHeight)
        return layout {
            OverlayContents(content: presentation.content).overlay(alignment: overlay.escapeHint?.alignment ?? .bottom) {
                presentation.activeEscapeHint.map { hint in
                    let spacing = theme.spacing
                    let padding = hint.padding ?? EdgeInsets(top: spacing.xs, leading: spacing.sm, bottom: spacing.xs, trailing: spacing.sm)
                    return Text(hint.message).textRole(hint.role).padding(padding).surface(hint.surface, in: theme.surfaceShape(hint.corners)).padding(hint.inset ?? spacing.sm).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }.modifier(SwipeModifier(presentation: presentation, isEnabled: isDismissible)).background {
            Color.clear.contentShape(.rect).allowsHitTesting(isDismissible && taps > 0).accessibilityHidden(true)
        }.gesture(tapped, isEnabled: isDismissible && taps == 1).simultaneousGesture(tapped, isEnabled: isDismissible && taps > 1)
    }
}

private struct OverlayContents: View {
    let content: OverlayContent

    var body: some View { content.view() }
}

private struct SwipeModifier: ViewModifier {
    private enum Input {
        case drag(CGSize)
        case scroll(WheelSample, Axis)
        case interrupted
    }

    private struct Wheel {
        var axis = Axis.vertical
        var sequence = WheelSequence<CGFloat>.idle

        mutating func receive(_ input: Input, swipe: Overlay.Swipe, direction: LayoutDirection, id: Overlay.Presentation.ID) -> (consumed: Bool, inputs: [OverlaySchedule.Input]) {
            let dismisses: Bool
            let consumed: Bool
            switch input {
            case .drag(let travel):
                dismisses = swipe.dismisses(at: travel, layoutDirection: direction)
                consumed = true
            case .scroll(let sample, let proposed):
                let step = swipe.receiving(sample, along: proposed, after: sequence, layoutDirection: direction)
                (axis, sequence) = (step.isConsumed ? proposed : axis, step.wheel)
                (dismisses, consumed) = (step.dismisses, step.isConsumed)
            case .interrupted:
                sequence = .idle
                return (false, [])
            }
            return (consumed, dismisses ? [.dismiss(id, .gesture, animated: true)] : [])
        }
    }

    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState private var pull = CGSize.zero
    @State private var wheel = Wheel()

    let presentation: Overlay.Presentation
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let swipe = presentation.overlay.swipe ?? Overlay.Swipe(toward: [])
        let isEnabled = isEnabled && !swipe.edges.isEmpty
        let scrolled = CGSize(along: wheel.axis, by: wheel.sequence.pendingPosition ?? 0)
        let offset = isEnabled ? swipe.shift(for: pull == .zero ? scrolled : pull, layoutDirection: layoutDirection) : .zero
        func receive(_ input: Input) -> Bool {
            let step = wheel.receive(input, swipe: swipe, direction: layoutDirection, id: presentation.id)
            presentation.controller?.send(step.inputs)
            return step.consumed
        }
        return content.offset(offset).motionAnimation(offset == .zero ? swipe.rebound : .instant, value: offset == .zero).gesture(
            DragGesture(minimumDistance: swipe.minimumDistance).updating($pull) { value, pull, _ in pull = value.translation }.onEnded { value in _ = receive(.drag(value.predictedEndTranslation)) },
            isEnabled: isEnabled
        ).onRoutedWheel(isEnabled: isEnabled) { delivery in
            switch delivery {
            case .packet(let packet, _, _, let onset):
                let axis = onset.map { _ in swipe.axis(along: packet.delta) } ?? wheel.axis
                return receive(.scroll(WheelSample(packet, axis: axis, startsSequence: onset != nil), axis))
            case .interrupted: return receive(.interrupted)
            }
        }.onChange(of: isEnabled) { wheel.sequence = .idle }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Presentation { fileprivate var activeEscapeHint: Overlay.EscapeHint? { isEscapeArmed ? overlay.escapeHint : nil } }

extension EnvironmentValues {
    var overlayReadingTechnologies: AccessibilityTechnologies {
        let voice: AccessibilityTechnologies = accessibilityVoiceOverEnabled ? .voiceOver : []
        return accessibilitySwitchControlEnabled ? voice.union(.switchControl) : voice
    }
}

extension Overlay.Swipe {
    func receiving(_ sample: WheelSample, along axis: Axis, after wheel: WheelSequence<CGFloat>, layoutDirection: LayoutDirection) -> (wheel: WheelSequence<CGFloat>, dismisses: Bool, isConsumed: Bool)
    {
        let next = wheel.accumulating(sample)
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
        edges.contains(length < 0 ? below : above) ? length : edges.isDisjoint(with: below.union(above)) ? 0 : rubberBand.offset(for: length, dimension: distance)
    }
}
