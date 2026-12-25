public import CoreGraphics
internal import Desktop
internal import Foundation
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
        sources = [source: initial]
    }

    public func update(_ interaction: SurfaceInteraction?) { update(interaction, from: ownSource) }

    func update(_ interaction: SurfaceInteraction?, from source: UUID) {
        sources[source] = nil
        sources[source] = interaction
        current =
            sources.values.reversed().filter(\.isActive).max { first, second in first.phase < second.phase }
            ?? SurfaceInteraction(normalizedLocation: interaction?.normalizedLocation ?? current.normalizedLocation)
    }
}

@Animatable private struct PointerTiltRotation: ViewModifier {
    var interaction: SurfaceInteraction
    @AnimatableIgnored let maximumAngle: Angle
    @AnimatableIgnored let perspective: CGFloat
    @AnimatableIgnored let whilePressed: Bool

    func body(content: Content) -> some View {
        let toward = interaction.location(whilePressed: whilePressed)
        content.rotation3DEffect(maximumAngle * (2 * toward.x - 1), axis: (x: 0, y: 1, z: 0), perspective: perspective).rotation3DEffect(
            maximumAngle * (1 - 2 * toward.y), axis: (x: 1, y: 0, z: 0), perspective: perspective)
    }
}

private struct PointerTiltModifier: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.configuredTheme.motion) private var motion
    @Environment(\.surfaceInteractionChannel) private var channel

    let maximumAngle: Angle
    let perspective: CGFloat
    let whilePressed: Bool

    func body(content: Content) -> some View {
        let interaction = channel?.current ?? .idle
        content.motionAnimation(.custom(interaction.isActive ? motion.follow : motion.release)) { view in
            view.modifier(PointerTiltRotation(interaction: interaction, maximumAngle: policy.permitsMotion ? maximumAngle : .zero, perspective: perspective, whilePressed: whilePressed))
        }.surfaceInteractionDemand()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var surfaceInteractionChannel: SurfaceInteractionChannel? }

extension View {
    public func pointerTilt(_ maximumAngle: Angle = .degrees(10), perspective: CGFloat = 1, whilePressed: Bool = false) -> some View {
        modifier(PointerTiltModifier(maximumAngle: maximumAngle, perspective: perspective, whilePressed: whilePressed)).contentShape(.interaction, .rect).surfaceInteractionScope()
    }
}
