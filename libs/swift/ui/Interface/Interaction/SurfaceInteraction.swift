public import CoreGraphics
internal import Desktop
package import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceInteraction: Equatable, Sendable {
    public enum Phase: Comparable, Hashable, CaseIterable, Sendable {
        case idle
        case hovered
        case pressed
        case dragging

        var controlState: ControlState { ControlState(isHovered: self >= .hovered, isPressed: self >= .pressed, isDragged: self == .dragging) }
    }

    public static let idle = Self()

    public let phase: Phase
    public private(set) var normalizedLocation: CGPoint
    public private(set) var velocity: CGVector
    public private(set) var presence: CGFloat
    public private(set) var press: CGFloat

    public init(phase: Phase = .idle, normalizedLocation: CGPoint = CGPoint(x: 0.5, y: 0.5), velocity: CGVector = .zero) {
        func unit(_ value: CGFloat) -> CGFloat { value.isFinite ? min(max(value, 0), 1) : 0.5 }
        self.phase = phase
        self.normalizedLocation = CGPoint(x: unit(normalizedLocation.x), y: unit(normalizedLocation.y))
        self.velocity = velocity.finiteOrZero
        presence = phase > .idle ? 1 : 0
        press = phase >= .pressed ? 1 : 0
    }

    public var isActive: Bool { phase > .idle }
    public var isPressed: Bool { phase >= .pressed }

    public func location(resting: UnitPoint = .center, whilePressed: Bool = false) -> UnitPoint {
        let share = whilePressed ? press : presence
        return UnitPoint(x: resting.x + (normalizedLocation.x - resting.x) * share, y: resting.y + (normalizedLocation.y - resting.y) * share)
    }

    func read(in direction: LayoutDirection) -> Self {
        var read = self
        (read.normalizedLocation.x, read.velocity.dx) = direction == .rightToLeft ? (1 - normalizedLocation.x, -velocity.dx) : (normalizedLocation.x, velocity.dx)
        return read
    }

    func lean(whilePressed: Bool = false) -> (share: Double, axis: (x: CGFloat, y: CGFloat, z: CGFloat)) {
        let toward = location(whilePressed: whilePressed)
        let (x, y) = (2 * toward.x - 1, 2 * toward.y - 1)
        let reach = hypot(x, y)
        return (Double(min(1, reach)), (x: reach > 0 ? -y : 1, y: x, z: 0))
    }
}

extension SurfaceInteraction: Animatable {
    public var animatableData: AnimatableValues<CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat> {
        get { AnimatableValues(normalizedLocation.x, normalizedLocation.y, velocity.dx, velocity.dy, presence, press) }
        set { (normalizedLocation.x, normalizedLocation.y, velocity.dx, velocity.dy, presence, press) = newValue.value }
    }
}

@MainActor @Observable public final class SurfaceInteractionChannel {
    public private(set) var current: SurfaceInteraction

    @ObservationIgnored private var sources: OrderedDictionary<UUID, SurfaceInteraction>

    private let ownSource: UUID

    public init(initial: SurfaceInteraction = .idle) {
        let source = UUID()
        ownSource = source
        current = initial
        sources = initial.isActive ? [source: initial] : [:]
    }

    public func update(_ interaction: SurfaceInteraction?) { update(interaction, from: ownSource) }

    package func update(_ interaction: SurfaceInteraction?, from source: UUID) {
        sources[source] = nil
        sources[source] = interaction?.isActive == true ? interaction : nil
        current = sources.values.reversed().max { first, second in first.phase < second.phase } ?? SurfaceInteraction(normalizedLocation: interaction?.normalizedLocation ?? current.normalizedLocation)
    }
}

@MainActor final class SurfaceInteractionSource {
    private let id = UUID()
    private weak var channel: SurfaceInteractionChannel?

    isolated deinit { channel?.update(nil, from: id) }

    func show(_ interaction: SurfaceInteraction?, on next: SurfaceInteractionChannel?) {
        let previous = channel === next ? nil : channel
        channel = next
        previous?.update(nil, from: id)
        next?.update(interaction, from: id)
    }
}

@Animatable private struct FollowedInteraction<Followed: ViewModifier>: ViewModifier {
    var interaction: SurfaceInteraction
    let follow: @MainActor (SurfaceInteraction) -> Followed

    func body(content: Content) -> some View { content.modifier(follow(interaction)) }
}

private struct InteractionFollower<Followed: ViewModifier>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.configuredTheme.motion) private var motion
    @Environment(\.layoutDirection) private var direction
    @Environment(\.surfaceInteractionChannel) private var channel

    let stated: SurfaceInteraction?
    let fallback: Motion.Fallback
    let follow: @MainActor (SurfaceInteraction) -> Followed

    func body(content: Content) -> some View {
        let measured = stated ?? channel?.current ?? .idle
        let interaction = policy.limited(by: fallback).permitsCrossfade ? measured.read(in: direction) : .idle
        content.motionAnimation(.custom(interaction.isActive ? motion.follow : motion.release), fallback: fallback) { view in
            view.modifier(FollowedInteraction(interaction: interaction, follow: follow))
        }.surfaceInteractionDemand(stated == nil)
    }
}

private struct Lean: ViewModifier {
    let share: Double
    let axis: (x: CGFloat, y: CGFloat, z: CGFloat)
    let maximumAngle: Angle
    let perspective: CGFloat

    func body(content: Content) -> some View { content.rotation3DEffect(maximumAngle * share, axis: axis, perspective: perspective) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var surfaceInteractionChannel: SurfaceInteractionChannel? }

extension View {
    public func following(_ interaction: SurfaceInteraction, fallback: Motion.Fallback = .cut, _ follow: @escaping @MainActor (SurfaceInteraction) -> some ViewModifier) -> some View {
        modifier(InteractionFollower(stated: interaction, fallback: fallback, follow: follow))
    }

    public func followingPointer(in shape: some Shape = Rectangle(), fallback: Motion.Fallback = .cut, _ follow: @escaping @MainActor (SurfaceInteraction) -> some ViewModifier) -> some View {
        modifier(InteractionFollower(stated: nil, fallback: fallback, follow: follow)).contentShape(.interaction, shape).surfaceInteractionScope(in: shape)
    }

    public func pointerTilt(_ maximumAngle: Angle = .degrees(10), in shape: some Shape = Rectangle(), perspective: CGFloat = 1, whilePressed: Bool = false) -> some View {
        followingPointer(in: shape) { pointer in
            let lean = pointer.lean(whilePressed: whilePressed)
            return Lean(share: lean.share, axis: lean.axis, maximumAngle: maximumAngle, perspective: perspective)
        }
    }
}
