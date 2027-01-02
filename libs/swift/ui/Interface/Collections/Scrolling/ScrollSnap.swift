private import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ScrollSnapSolver: ScrollTargetBehavior, Equatable, Sendable {
    public enum Mode: Hashable, Sendable {
        case detents([CGFloat], magneticThreshold: CGFloat = 0)
        case stride(CGFloat, offset: CGFloat = 0)
        case magneticEdges(threshold: CGFloat)
    }

    public let mode: Mode
    public let axes: Axis.Set
    private let deceleration: DecelerationCurve

    public init(mode: Mode, axes: Axis.Set = .vertical, decelerationRate: Double = DecelerationCurve.defaultRate) {
        self.mode = mode
        self.axes = axes
        deceleration = DecelerationCurve(rate: decelerationRate > 0 && decelerationRate < 1 ? decelerationRate : DecelerationCurve.defaultRate)
    }

    public func resolveTarget(proposedOffset: CGFloat, velocity: CGFloat, containerLength: CGFloat, contentLength: CGFloat, motion: Motion = Motion()) -> CGFloat {
        let length = contentLength.isFinite && containerLength.isFinite ? max(0, contentLength - max(0, containerLength)) : 0
        let limits = 0...length
        let current = proposedOffset.isFinite ? proposedOffset[within: limits] : 0
        let momentum = QuarticMomentum(initialVelocity: Double(velocity), deceleration: motion.momentumDeceleration, maxDuration: motion.maximumMomentumDuration)
        let tail = deceleration.displacement(momentum.initialVelocity, at: .infinity)
        let projected = (current + CGFloat((momentum.totalOffset + tail) / 2))[within: limits]
        switch mode {
        case .detents(let detents, let threshold):
            let nearest = detents.lazy.filter(\.isFinite).map { $0[within: limits] }.min { left, right in (abs(left - projected), left) < (abs(right - projected), right) } ?? current
            return !(threshold > 0) || abs(nearest - current) <= threshold || momentum.initialVelocity != 0 ? nearest : current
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

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let motion = context.theme.motion
        func resolved(_ axis: Axis.Set, _ offset: CGFloat, _ velocity: CGFloat, _ container: CGFloat, _ content: CGFloat) -> CGFloat {
            axes.contains(axis) ? resolveTarget(proposedOffset: offset, velocity: velocity, containerLength: container, contentLength: content, motion: motion) : offset
        }
        let (origin, velocity, container, content) = (target.rect.origin, context.velocity, context.containerSize, context.contentSize)
        target.rect.origin = CGPoint(x: resolved(.horizontal, origin.x, velocity.dx, container.width, content.width), y: resolved(.vertical, origin.y, velocity.dy, container.height, content.height))
    }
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

extension ScrollTargetBehavior where Self == ScrollSnapSolver {
    public static func detents(_ detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0, decelerationRate: Double = DecelerationCurve.defaultRate) -> Self {
        Self(mode: .detents(detents, magneticThreshold: magneticThreshold), axes: axes, decelerationRate: decelerationRate)
    }

    public static func stride(_ step: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical, decelerationRate: Double = DecelerationCurve.defaultRate) -> Self {
        Self(mode: .stride(step, offset: offset), axes: axes, decelerationRate: decelerationRate)
    }

    public static func magneticEdges(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal], decelerationRate: Double = DecelerationCurve.defaultRate) -> Self {
        Self(mode: .magneticEdges(threshold: threshold), axes: axes, decelerationRate: decelerationRate)
    }
}
