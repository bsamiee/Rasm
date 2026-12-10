public import CoreGraphics
public import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ScrollSnapSolver: Equatable, Hashable, Sendable {
    // --- [TYPES]

    public enum Mode: Equatable, Hashable, Sendable {
        case detents([CGFloat], magneticThreshold: CGFloat = 0)
        case stride(CGFloat, offset: CGFloat = 0)
        case magneticEdges(threshold: CGFloat)
    }

    // --- [STATE]

    public let mode: Mode
    public let decelerationRate: Double

    public init(mode: Mode, decelerationRate: Double = 0.998) {
        self.mode = mode
        self.decelerationRate = decelerationRate.isFinite && decelerationRate > 0 && decelerationRate < 1 ? decelerationRate : 0.998
    }

    // --- [RESOLUTION]

    public func projectedOffset(from offset: CGFloat, velocity: CGFloat) -> CGFloat {
        guard offset.isFinite else { return 0 }
        guard velocity.isFinite, velocity != 0 else { return offset }
        let momentum = QuarticMomentum(initialVelocity: Double(velocity), deceleration: QuarticMomentum.defaultDeceleration)
        let exponentialTail = (Double(velocity) / 1000.0) * decelerationRate / (1.0 - decelerationRate)
        let blended = 0.5 * (momentum.totalOffset + exponentialTail)
        return offset + CGFloat(blended)
    }

    public func resolveTarget(
        proposedOffset: CGFloat,
        velocity: CGFloat,
        containerLength: CGFloat,
        contentLength: CGFloat,
    ) -> CGFloat {
        let maxOffset = max(0, contentLength.isFinite && containerLength.isFinite ? contentLength - containerLength : 0)
        let clamped = min(max(proposedOffset.isFinite ? proposedOffset : 0, 0), maxOffset)
        switch mode {
            case .detents(let rawDetents, let threshold):
                let candidates =
                    rawDetents
                    .filter(\.isFinite)
                    .map { detent in min(max(detent, 0), maxOffset) }
                    .sorted()
                guard !candidates.isEmpty else { return clamped }
                let projected = min(max(projectedOffset(from: clamped, velocity: velocity), 0), maxOffset)
                let nearest = candidates.min { lhs, rhs in abs(lhs - projected) < abs(rhs - projected) } ?? clamped
                guard threshold > 0 else { return nearest }
                return abs(nearest - clamped) <= threshold || abs(velocity) > 0 ? nearest : clamped
            case .stride(let step, let offset):
                guard step.isFinite, step > 0 else { return clamped }
                let projected = min(max(projectedOffset(from: clamped, velocity: velocity), 0), maxOffset)
                let index = ((projected - offset) / step).rounded()
                let snapped = offset + index * step
                return min(max(snapped, 0), maxOffset)
            case .magneticEdges(let threshold):
                guard maxOffset > 0, threshold.isFinite, threshold > 0 else { return clamped }
                let projected = min(max(projectedOffset(from: clamped, velocity: velocity), 0), maxOffset)
                if projected <= threshold { return 0 }
                if maxOffset - projected <= threshold { return maxOffset }
                return clamped
        }
    }
}

public struct ScrollOverscrollProjection: Equatable, Hashable, Sendable {
    public let rubberBand: RubberBand

    public init(resistance: Double = RubberBand.defaultResistance) {
        rubberBand = RubberBand(resistance: resistance)
    }

    public func clampedOffset(
        for proposed: CGFloat,
        viewportLength: CGFloat,
        contentLength: CGFloat,
        allowsElasticity: Bool,
    ) -> CGFloat {
        guard proposed.isFinite else { return 0 }
        let maxOffset = max(0, contentLength.isFinite && viewportLength.isFinite ? contentLength - viewportLength : 0)
        guard allowsElasticity else {
            return min(max(proposed, 0), maxOffset)
        }
        if proposed < 0 {
            return CGFloat(rubberBand.offset(for: Double(proposed), dimension: Double(max(1, viewportLength))))
        }
        if proposed > maxOffset {
            let excess = proposed - maxOffset
            return maxOffset + CGFloat(rubberBand.offset(for: Double(excess), dimension: Double(max(1, viewportLength))))
        }
        return proposed
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension ScrollSnapSolver {
    public func apply(to target: inout ScrollTarget, context: ScrollTargetBehaviorContext, axes: Axis.Set) {
        if axes.contains(.vertical) {
            target.rect.origin.y = resolveTarget(
                proposedOffset: target.rect.origin.y,
                velocity: context.velocity.dy,
                containerLength: context.containerSize.height,
                contentLength: context.contentSize.height,
            )
        }
        if axes.contains(.horizontal) {
            target.rect.origin.x = resolveTarget(
                proposedOffset: target.rect.origin.x,
                velocity: context.velocity.dx,
                containerLength: context.containerSize.width,
                contentLength: context.contentSize.width,
            )
        }
    }
}

public struct DetentScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    public let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0) {
        solver = ScrollSnapSolver(mode: .detents(detents, magneticThreshold: magneticThreshold))
        self.axes = axes
    }

    public init(stride: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical) {
        solver = ScrollSnapSolver(mode: .stride(stride, offset: offset))
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        solver.apply(to: &target, context: context, axes: axes)
    }
}

public struct MagneticEdgeScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    public let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal]) {
        solver = ScrollSnapSolver(mode: .magneticEdges(threshold: threshold))
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        solver.apply(to: &target, context: context, axes: axes)
    }
}

extension ScrollTargetBehavior where Self == DetentScrollTargetBehavior {
    public static func detents(_ detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0) -> Self {
        DetentScrollTargetBehavior(detents: detents, axes: axes, magneticThreshold: magneticThreshold)
    }

    public static func stride(_ step: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical) -> Self {
        DetentScrollTargetBehavior(stride: step, offset: offset, axes: axes)
    }
}

extension ScrollTargetBehavior where Self == MagneticEdgeScrollTargetBehavior {
    public static func magneticEdges(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal]) -> Self {
        MagneticEdgeScrollTargetBehavior(threshold: threshold, axes: axes)
    }
}
