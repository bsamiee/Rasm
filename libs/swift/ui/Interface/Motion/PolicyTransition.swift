public import CoreGraphics
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PolicyTransition<Base: Transition>: Transition {
    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    @Environment(\.motionPolicy) private var policy

    fileprivate let base: Base
    fileprivate let limit: Motion.Policy
    fileprivate let fallback: Motion.Fallback

    public func body(content: Content, phase: TransitionPhase) -> some View {
        switch max(policy, limit).limited(by: fallback) {
        case .system: base.apply(content: content, phase: phase)
        case .reduced: OpacityTransition().apply(content: content, phase: phase)
        case .disabled: content
        }
    }
}

extension PolicyTransition: Sendable where Base: Sendable {}

public struct SlideTransition: Transition, Sendable {
    @Environment(\.configuredTheme.motion.slideFadeOffset) private var themeDistance

    fileprivate let edge: Edge
    fileprivate let distance: CGFloat?

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let distance = distance ?? themeDistance
        let travel = phase.isIdentity ? 0 : distance
        content.offset(x: edge.outwardNormal.dx * travel, y: edge.outwardNormal.dy * travel)
    }
}

public struct ReboundTransition: Transition, Sendable {
    @Environment(\.layoutDirection) private var direction

    fileprivate let edge: Edge
    fileprivate let limit: CGFloat

    public func body(content: Content, phase: TransitionPhase) -> some View { content.modifier(Rebound(edge: edge.physical(in: direction), limit: limit, travel: phase.isIdentity ? 0 : 1)) }
}

public struct TurnTransition: Transition, Sendable {
    fileprivate let arrival: Angle
    fileprivate let departure: Angle
    fileprivate let axis: Axis
    fileprivate let anchor: UnitPoint
    fileprivate let perspective: CGFloat

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let angle: Angle =
            switch phase {
            case .willAppear: arrival
            case .identity: .zero
            case .didDisappear: departure
            }
        content.modifier(TurnedFace(angle: angle, axis: axis, anchor: anchor, perspective: perspective))
    }
}

public struct ExposureTransition: Transition, Sendable {
    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    fileprivate let brightness: Double
    fileprivate let saturation: Double
    fileprivate let contrast: Double
    fileprivate let blur: CGFloat
    fileprivate let isOpaque: Bool

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let (saturation, contrast, brightness, blur) = phase.isIdentity ? (1, 1, 0, 0) : (self.saturation, self.contrast, self.brightness, self.blur)
        content.saturation(saturation).contrast(contrast).brightness(brightness).blur(radius: blur, opaque: isOpaque)
    }
}

nonisolated struct Rebound: GeometryEffect {
    let edge: Edge
    let limit: CGFloat
    var travel: CGFloat

    var animatableData: CGFloat {
        get { travel * 128 }
        set { travel = newValue / 128 }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let outward = edge.outwardNormal
        let away = max(0, travel)
        let length = 1 + CGFloat(RubberBand(resistance: 1).offset(for: Double(min(0, travel)), dimension: Double(min(1, limit))))
        let (x, y) = edge.oriented(length, 1 / length)
        let wall = CGPoint(x: size.width * (1 - outward.dx) / 2, y: size.height * (1 - outward.dy) / 2)
        let place = CGAffineTransform(translationX: wall.x + outward.dx * away * size.width, y: wall.y + outward.dy * away * size.height)
        return ProjectionTransform(place.scaledBy(x: x, y: y).translatedBy(x: -wall.x, y: -wall.y))
    }
}

@Animatable private struct TurnedFace: ViewModifier {
    var angle: Angle
    let axis: Axis
    let anchor: UnitPoint
    let perspective: CGFloat

    func body(content: Content) -> some View {
        let rotation: (x: CGFloat, y: CGFloat, z: CGFloat) = axis == .horizontal ? (1, 0, 0) : (0, 1, 0)
        content.rotation3DEffect(angle, axis: rotation, anchor: anchor, perspective: perspective).opacity(abs(angle.degrees) < 90 ? 1 : 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Transition {
    public func respectingPolicy(atLeast limit: Motion.Policy = .system, fallback: Motion.Fallback = .fade) -> PolicyTransition<Self> { PolicyTransition(base: self, limit: limit, fallback: fallback) }
}

extension Transition where Self == SlideTransition { public static func slide(toward edge: Edge, distance: CGFloat? = nil) -> Self { Self(edge: edge, distance: distance) } }

extension Transition where Self == ReboundTransition { public static func rebound(from edge: Edge, squash limit: CGFloat = 0.25) -> Self { Self(edge: edge, limit: limit) } }

extension Transition where Self == TurnTransition {
    public static func flip(about axis: Axis = .vertical, anchor: UnitPoint = .center, perspective: CGFloat = 0.5) -> Self {
        Self(arrival: .degrees(-180), departure: .degrees(180), axis: axis, anchor: anchor, perspective: perspective)
    }

    public static func unfold(from edge: Edge, angle: Angle = .degrees(90), perspective: CGFloat = 0.5) -> Self {
        let outward = edge.outwardNormal
        let folded = angle * Double(outward.dy - outward.dx)
        return Self(arrival: folded, departure: folded, axis: edge.isHorizontal ? .vertical : .horizontal, anchor: edge.unitPoint, perspective: perspective)
    }
}

extension Transition where Self == ExposureTransition {
    public static func exposure(_ brightness: Double = 0.85, saturation: Double = 0.5, contrast: Double = 0.5, blur: CGFloat = 5, isOpaque: Bool = true) -> Self {
        Self(brightness: brightness, saturation: saturation, contrast: contrast, blur: blur, isOpaque: isOpaque)
    }
}
