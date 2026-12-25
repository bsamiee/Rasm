public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceInteraction: Equatable, Sendable {
    public enum Phase: Hashable, CaseIterable, Sendable {
        case idle
        case hovered
        case pressed
        case dragging

        fileprivate var priority: Int {
            switch self {
            case .idle: 0
            case .hovered: 1
            case .pressed: 2
            case .dragging: 3
            }
        }
    }

    public static let idle = Self()

    public let phase: Phase
    public let normalizedLocation: CGPoint
    public let velocity: CGVector

    public init(phase: Phase = .idle, normalizedLocation: CGPoint = CGPoint(x: 0.5, y: 0.5), velocity: CGVector = .zero) {
        self.phase = phase
        self.normalizedLocation = CGPoint(x: normalizedLocation.x.isFinite ? min(max(normalizedLocation.x, 0), 1) : 0.5, y: normalizedLocation.y.isFinite ? min(max(normalizedLocation.y, 0), 1) : 0.5)
        self.velocity = velocity.finiteOrZero
    }

    public var isActive: Bool { phase != .idle }

    public var isHovered: Bool { phase == .hovered }

    public var isPressed: Bool { phase == .pressed || phase == .dragging }
}

@MainActor @Observable public final class SurfaceInteractionChannel {
    public private(set) var current: SurfaceInteraction
    private let manualSource = UUID()
    @ObservationIgnored private var sources: OrderedDictionary<UUID, SurfaceInteraction> = [:]
    @ObservationIgnored private var idle = SurfaceInteraction.idle

    public init(initial: SurfaceInteraction = .idle) {
        current = initial
        idle = initial.isActive ? .idle : initial
        sources[manualSource] = initial.isActive ? initial : nil
    }

    public func update(_ interaction: SurfaceInteraction) { update(interaction, from: manualSource) }

    public func reset() { update(nil, from: manualSource) }

    func update(_ interaction: SurfaceInteraction?, from source: UUID) {
        sources[source] = nil
        sources[source] = interaction.flatMap { contribution in contribution.isActive ? contribution : nil }
        switch (source == manualSource, interaction?.isActive) {
        case (true, false), (true, nil): idle = interaction ?? .idle
        default: break
        }
        current = sources.values.reversed().max { first, second in first.phase.priority < second.phase.priority } ?? idle
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var surfaceInteractionChannel: SurfaceInteractionChannel? }
