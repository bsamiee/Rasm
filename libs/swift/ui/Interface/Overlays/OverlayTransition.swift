public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    public enum ReplacementTransition: Hashable, Sendable {
        case ownTransitions
        case crossfade
        case fadeIn
        case fadeOut
        case cut

        var descriptor: (keepsLeavingCard: Bool, fadesLeavingCard: Bool, insertion: Insertion) {
            switch self {
            case .ownTransitions: (false, false, .original)
            case .crossfade: (true, true, .fade)
            case .fadeIn: (true, false, .fade)
            case .fadeOut: (true, true, .immediate)
            case .cut: (false, false, .immediate)
            }
        }

        enum Insertion { case original, fade, immediate }

        @MainActor func transition(insteadOf own: some Transition) -> any Transition {
            switch descriptor.insertion {
            case .original: own
            case .fade: AsymmetricTransition(insertion: OpacityTransition(), removal: own)
            case .immediate: AsymmetricTransition(insertion: IdentityTransition(), removal: own)
            }
        }
    }
}

public struct GrowTransition: Transition, Sendable {
    @Environment(\.overlayPresentation) private var presentation
    @Environment(\.layoutDirection) private var layoutDirection

    fileprivate let anchor: UnitPoint
    fileprivate let entrance: CGFloat
    fileprivate let exit: CGFloat

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let scale: CGFloat =
            switch phase {
            case .willAppear: entrance
            case .identity: 1
            case .didDisappear: exit
            }
        content.modifier(GrowModifier(origin: presentation?.origin, anchor: anchor, isMirrored: layoutDirection == .rightToLeft, scale: scale)).opacity(phase.isIdentity ? 1 : 0)
    }
}

@Animatable private struct GrowModifier: ViewModifier {
    let origin: CGPoint?
    let anchor: UnitPoint
    let isMirrored: Bool
    var scale: CGFloat

    func body(content: Content) -> some View {
        content.visualEffect { [origin, anchor, isMirrored, scale] effect, proxy in
            let frame = proxy.frame(in: .named(OverlaySpace.canvas))
            return effect.scaleEffect(scale, anchor: origin.flatMap { frame.unitPoint(of: $0, isMirrored: isMirrored) } ?? anchor)
        }
    }
}

enum OverlaySpace: Hashable { case canvas }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Transition where Self == GrowTransition {
    public static func growing(from anchor: UnitPoint = .center, entrance: CGFloat = 0.9, exit: CGFloat = 0.97) -> Self { Self(anchor: anchor, entrance: entrance, exit: exit) }
}

extension CGRect {
    func point(at anchor: UnitPoint, fitting size: CGSize = .zero) -> CGPoint { CGPoint(x: minX + (width - size.width) * anchor.x, y: minY + (height - size.height) * anchor.y) }

    fileprivate func unitPoint(of point: CGPoint, isMirrored: Bool) -> UnitPoint? {
        let across = (point.x - minX) / width
        return width > 0 && height > 0 ? UnitPoint(x: isMirrored ? 1 - across : across, y: (point.y - minY) / height) : nil
    }
}
