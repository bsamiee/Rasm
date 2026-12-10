public import AppKit
internal import CoreGraphics
public import Foundation
internal import Interaction
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct DecelerationCurve: Equatable, Sendable {
    public static let defaultRate: Double = 0.998
    public static let defaultStopThreshold: Double = 0.5

    public let initialVelocity: CGVector
    public let decelerationRate: Double
    public let stopThreshold: Double

    public init(
        initialVelocity: CGVector,
        decelerationRate: Double = Self.defaultRate,
        stopThreshold: Double = Self.defaultStopThreshold,
    ) {
        self.initialVelocity = CGVector(
            dx: initialVelocity.dx.isFinite ? initialVelocity.dx : 0,
            dy: initialVelocity.dy.isFinite ? initialVelocity.dy : 0,
        )
        self.decelerationRate =
            decelerationRate.isFinite && decelerationRate > 0 && decelerationRate < 1
            ? decelerationRate
            : Self.defaultRate
        self.stopThreshold =
            stopThreshold.isFinite && stopThreshold > 0
            ? stopThreshold
            : Self.defaultStopThreshold
    }

    private var decayConstant: Double {
        -1000.0 * log(decelerationRate)
    }

    public var duration: TimeInterval {
        let speed = hypot(initialVelocity.dx, initialVelocity.dy)
        guard speed > stopThreshold else { return 0 }
        return max(0, log(speed / stopThreshold) / decayConstant)
    }

    public var totalDisplacement: CGSize {
        let lambda = decayConstant
        guard lambda > 0, duration > 0 else { return .zero }
        return CGSize(
            width: initialVelocity.dx / lambda,
            height: initialVelocity.dy / lambda,
        )
    }

    public func velocity(at elapsed: TimeInterval) -> CGVector {
        guard elapsed.isFinite, elapsed >= 0, elapsed < duration else { return .zero }
        let factor = exp(-decayConstant * elapsed)
        return CGVector(dx: initialVelocity.dx * factor, dy: initialVelocity.dy * factor)
    }

    public func displacement(at elapsed: TimeInterval) -> CGSize {
        guard elapsed.isFinite, elapsed > 0 else { return .zero }
        let total = duration
        guard total > 0 else { return .zero }
        if elapsed >= total {
            return totalDisplacement
        }
        let lambda = decayConstant
        let factor = (1.0 - exp(-lambda * elapsed)) / lambda
        return CGSize(width: initialVelocity.dx * factor, height: initialVelocity.dy * factor)
    }
}

public struct RubberBandConstraint: Equatable, Sendable {
    public static let defaultCoefficient: Double = 0.55

    public let coefficient: Double
    public let dimension: Double

    public init(dimension: Double, coefficient: Double = Self.defaultCoefficient) {
        self.dimension = dimension.isFinite && dimension > 0 ? dimension : 1
        self.coefficient = coefficient.isFinite && coefficient > 0 ? coefficient : Self.defaultCoefficient
    }

    public func displaced(for distance: Double) -> Double {
        guard distance.isFinite, distance != 0 else { return 0 }
        let magnitude = abs(distance)
        let shifted = (coefficient * magnitude * dimension) / (dimension + coefficient * magnitude)
        return distance < 0 ? -shifted : shifted
    }

    public func derivative(at distance: Double) -> Double {
        guard distance.isFinite else { return 0 }
        let denominator = dimension + coefficient * abs(distance)
        guard denominator > 0 else { return 0 }
        return (coefficient * dimension * dimension) / (denominator * denominator)
    }

    public func inverse(for visualOffset: Double) -> Double {
        guard visualOffset.isFinite, visualOffset != 0 else { return 0 }
        let magnitude = min(abs(visualOffset), dimension.nextDown)
        let inverted = (magnitude * dimension) / (coefficient * (dimension - magnitude))
        return visualOffset < 0 ? -inverted : inverted
    }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect) -> CGPoint {
        guard proposed.x.isFinite, proposed.y.isFinite, !limits.isNull else { return proposed }
        return CGPoint(
            x: clampAxis(proposed.x, min: limits.minX, max: limits.maxX),
            y: clampAxis(proposed.y, min: limits.minY, max: limits.maxY),
        )
    }

    private func clampAxis(_ value: Double, min lower: Double, max upper: Double) -> Double {
        switch value {
            case ..<lower: lower + displaced(for: value - lower)
            case ...upper: value
            default: upper + displaced(for: value - upper)
        }
    }
}

public struct LogZoomSpring: Equatable, Sendable {
    public let startScale: CGFloat
    public let targetScale: CGFloat
    public let anchor: CGPoint
    public let initialLogVelocity: Double
    public let spring: Spring

    public init?(
        startScale: CGFloat,
        targetScale: CGFloat,
        anchor: CGPoint,
        initialLogVelocity: Double = 0,
        spring: Spring = .snappy,
    ) {
        guard startScale.isFinite, startScale > 0,
            targetScale.isFinite, targetScale > 0,
            anchor.x.isFinite, anchor.y.isFinite,
            initialLogVelocity.isFinite
        else { return nil }
        self.startScale = startScale
        self.targetScale = targetScale
        self.anchor = anchor
        self.initialLogVelocity = initialLogVelocity
        self.spring = spring
    }

    public var settlingDuration: TimeInterval {
        let logDelta = log(targetScale / startScale)
        return abs(logDelta) < 1e-6 && abs(initialLogVelocity) < 1e-4
            ? 0
            : spring.settlingDuration(target: logDelta, initialVelocity: initialLogVelocity, epsilon: 1e-4)
    }

    public func scale(at elapsed: TimeInterval) -> CGFloat {
        guard elapsed.isFinite, elapsed > 0 else { return startScale }
        guard elapsed < settlingDuration else { return targetScale }
        let logDelta = log(targetScale / startScale)
        let offset = spring.value(target: logDelta, initialVelocity: initialLogVelocity, time: elapsed)
        return startScale * exp(offset)
    }

    public func isSettled(at elapsed: TimeInterval) -> Bool {
        !elapsed.isFinite || elapsed >= settlingDuration
    }
}

public struct VelocityEstimator: Equatable, Sendable {
    public let windowDuration: TimeInterval
    private var samples: [(location: CGPoint, timestamp: TimeInterval)] = []

    public init(windowDuration: TimeInterval = 0.05) {
        self.windowDuration = windowDuration.isFinite && windowDuration > 0 ? windowDuration : 0.05
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.windowDuration == rhs.windowDuration
            && lhs.samples.count == rhs.samples.count
            && zip(lhs.samples, rhs.samples).allSatisfy { left, right in
                left.location == right.location && left.timestamp == right.timestamp
            }
    }

    public mutating func record(location: CGPoint, timestamp: TimeInterval) {
        guard location.x.isFinite, location.y.isFinite, timestamp.isFinite else { return }
        if let last = samples.last, timestamp < last.timestamp {
            samples.removeAll(keepingCapacity: true)
        }
        samples.append((location, timestamp))
        let cutoff = timestamp - windowDuration
        if samples.count > 2 {
            let dropCount = samples.dropFirst().dropLast().prefix { sample in sample.timestamp < cutoff }.count
            if dropCount > 0 { samples.removeFirst(dropCount) }
        }
    }

    public var velocity: CGVector {
        guard let first = samples.first, let last = samples.last else { return .zero }
        let dt = last.timestamp - first.timestamp
        guard dt > 1e-6 else { return .zero }
        return CGVector(
            dx: (last.location.x - first.location.x) / dt,
            dy: (last.location.y - first.location.y) / dt,
        )
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }
}

public enum CanvasWheelSequence: Equatable, Sendable {
    // --- [STATE]

    public enum Mode: Equatable, Sendable {
        case pan
        case zoom
    }

    case idle
    case direct(Mode)
    case released(Mode)

    // --- [ROUTING]

    public mutating func route(
        _ directPhase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        modifiers: NSEvent.ModifierFlags,
    ) -> Mode? {
        route(
            directPhase: WheelPhase(appKitPhase: directPhase),
            momentumPhase: WheelPhase(appKitPhase: momentumPhase),
            isZoomModifierPressed: !modifiers.isDisjoint(with: [.command, .control]),
        )
    }

    mutating func route(
        directPhase: WheelPhase,
        momentumPhase: WheelPhase,
        isZoomModifierPressed: Bool,
    ) -> Mode? {
        let isMomentum = !momentumPhase.isEmpty
        let phase = isMomentum ? momentumPhase : directPhase
        let ends = !phase.isDisjoint(with: [.ended, .cancelled])
        let intent: Mode = isZoomModifierPressed ? .zoom : .pan
        switch (isMomentum, self) {
            case (false, _) where phase.isEmpty:
                return intent
            case (_, _) where phase.contains(.mayBegin), (true, _) where ends:
                self = .idle
            case (false, .direct(let mode)) where ends:
                self = .released(mode)
            case (_, _) where ends || phase.isDisjoint(with: [.began, .changed]):
                break
            case (true, .direct(let mode)), (true, .released(let mode)):
                self = .released(mode)
                return mode == .pan ? .pan : nil
            case (true, .idle):
                return .pan
            case (false, .direct(let mode)) where !phase.contains(.began):
                return mode
            case (false, _):
                self = .direct(intent)
                return intent
        }
        return nil
    }
}
