public import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ScrollSnapSolver: Equatable, Hashable, Sendable {
    enum Mode: Equatable, Hashable, Sendable {
        case detents([CGFloat], magneticThreshold: CGFloat = 0)
        case stride(CGFloat, offset: CGFloat = 0)
        case magneticEdges(threshold: CGFloat)
    }

    let mode: Mode
    let decelerationRate: Double

    init(mode: Mode, decelerationRate: Double = DecelerationCurve.defaultRate) {
        self.mode = mode
        self.decelerationRate = decelerationRate > 0 && decelerationRate < 1 ? decelerationRate : DecelerationCurve.defaultRate
    }

    func projectedOffset(from offset: CGFloat, velocity: CGFloat) -> CGFloat {
        switch (offset.isFinite, velocity.isFinite && velocity != 0) {
        case (false, _): return 0
        case (true, false): return offset
        case (true, true):
            let momentum = QuarticMomentum(initialVelocity: Double(velocity))
            let exponentialTail = Double(velocity) / 1000 * decelerationRate / (1 - decelerationRate)
            return offset + CGFloat(0.5 * (momentum.totalOffset + exponentialTail))
        }
    }

    func resolveTarget(proposedOffset: CGFloat, velocity: CGFloat, containerLength: CGFloat, contentLength: CGFloat) -> CGFloat {
        let length = contentLength.isFinite && containerLength.isFinite ? max(0, contentLength - max(0, containerLength)) : 0
        let limits = 0...length
        let current = proposedOffset.isFinite ? proposedOffset[within: limits] : 0
        let projected = projectedOffset(from: current, velocity: velocity)[within: limits]
        switch mode {
        case .detents(let detents, let threshold):
            let nearest = detents.lazy.filter(\.isFinite).map { $0[within: limits] }.min { left, right in (abs(left - projected), left) < (abs(right - projected), right) } ?? current
            return !(threshold > 0) || abs(nearest - current) <= threshold || (velocity.isFinite && velocity != 0) ? nearest : current
        case .stride(let step, let offset) where step.isFinite && step > 0 && offset.isFinite:
            let index = ((projected - offset) / step).rounded()
            let target = offset.addingProduct(index, step)
            return target.isFinite ? target[within: limits] : current
        case .magneticEdges(let threshold) where length > 0 && threshold.isFinite && threshold > 0:
            let toStart = projected
            let toEnd = length - projected
            return min(toStart, toEnd) <= threshold ? (toStart <= toEnd ? 0 : length) : current
        case .stride, .magneticEdges: return current
        }
    }
}

extension ScrollSnapSolver {
    func apply(to target: inout ScrollTarget, context: ScrollTargetBehaviorContext, axes: Axis.Set) {
        let x = target.rect.origin.x
        let y = target.rect.origin.y
        let horizontal =
            axes.contains(.horizontal) ? resolveTarget(proposedOffset: x, velocity: context.velocity.dx, containerLength: context.containerSize.width, contentLength: context.contentSize.width) : x
        let vertical =
            axes.contains(.vertical) ? resolveTarget(proposedOffset: y, velocity: context.velocity.dy, containerLength: context.containerSize.height, contentLength: context.contentSize.height) : y
        target.rect.origin = CGPoint(x: horizontal, y: vertical)
    }
}

public struct DetentScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0, decelerationRate: Double = DecelerationCurve.defaultRate) {
        solver = ScrollSnapSolver(mode: .detents(detents, magneticThreshold: magneticThreshold), decelerationRate: decelerationRate)
        self.axes = axes
    }

    public init(stride: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical, decelerationRate: Double = DecelerationCurve.defaultRate) {
        solver = ScrollSnapSolver(mode: .stride(stride, offset: offset), decelerationRate: decelerationRate)
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) { solver.apply(to: &target, context: context, axes: axes) }
}

public struct MagneticEdgeScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal], decelerationRate: Double = DecelerationCurve.defaultRate) {
        solver = ScrollSnapSolver(mode: .magneticEdges(threshold: threshold), decelerationRate: decelerationRate)
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) { solver.apply(to: &target, context: context, axes: axes) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RubberBand {
    public func clampedOffset(for proposed: CGFloat, viewportLength: CGFloat, contentLength: CGFloat, allowsElasticity: Bool) -> CGFloat {
        let valid = proposed.isFinite && viewportLength.isFinite && contentLength.isFinite ? proposed : nil
        return valid.map { proposed in
            let length = max(0, contentLength - max(0, viewportLength))
            return allowsElasticity ? clampedOffset(proposed, within: 0...Double(length), dimension: viewportLength) : proposed[within: 0...length]
        } ?? 0
    }
}

extension ScrollTargetBehavior where Self == DetentScrollTargetBehavior {
    public static func detents(_ detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0, decelerationRate: Double = DecelerationCurve.defaultRate) -> Self {
        DetentScrollTargetBehavior(detents: detents, axes: axes, magneticThreshold: magneticThreshold, decelerationRate: decelerationRate)
    }

    public static func stride(_ step: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical, decelerationRate: Double = DecelerationCurve.defaultRate) -> Self {
        DetentScrollTargetBehavior(stride: step, offset: offset, axes: axes, decelerationRate: decelerationRate)
    }
}

extension ScrollTargetBehavior where Self == MagneticEdgeScrollTargetBehavior {
    public static func magneticEdges(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal], decelerationRate: Double = DecelerationCurve.defaultRate) -> Self {
        MagneticEdgeScrollTargetBehavior(threshold: threshold, axes: axes, decelerationRate: decelerationRate)
    }
}
