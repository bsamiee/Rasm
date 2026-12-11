public import AppKit
public import CoreGraphics
public import Foundation
internal import Interaction
public import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum CanvasCoordinateSpace: Hashable {
    case viewport

    static var named: NamedCoordinateSpace { .named(Self.viewport) }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasViewport: Equatable, Sendable {
    // --- [CONSTANTS]

    public static let defaultScaleRange: ClosedRange<CGFloat> = 0.001...32
    public static let defaultNearestSamplingMinimumZoom: CGFloat = 2.0
    public static let defaultPixelGridMinimumZoom: CGFloat = 8.0

    // --- [TRANSFORM]

    public private(set) var offset: CGPoint
    public private(set) var scale: CGFloat
    public private(set) var rotation: Angle
    public private(set) var backingScale: CGFloat
    public private(set) var followsFit: Bool
    public private(set) var viewportSize: CGSize
    public let scaleRange: ClosedRange<CGFloat>
    public let nearestSamplingMinimumZoom: CGFloat
    public let pixelGridMinimumZoom: CGFloat

    public init(
        nearestSamplingMinimumZoom: CGFloat = Self.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = Self.defaultPixelGridMinimumZoom,
    ) {
        offset = .zero
        scale = 1
        rotation = .zero
        backingScale = 1
        followsFit = false
        viewportSize = .zero
        scaleRange = Self.defaultScaleRange
        self.nearestSamplingMinimumZoom =
            nearestSamplingMinimumZoom.isFinite && nearestSamplingMinimumZoom > 0
            ? nearestSamplingMinimumZoom : Self.defaultNearestSamplingMinimumZoom
        self.pixelGridMinimumZoom =
            pixelGridMinimumZoom.isFinite && pixelGridMinimumZoom > 0
            ? pixelGridMinimumZoom : Self.defaultPixelGridMinimumZoom
    }

    public init?(
        offset: CGPoint = .zero,
        scale: CGFloat = 1,
        rotation: Angle = .zero,
        backingScale: CGFloat = 1,
        followsFit: Bool = false,
        viewportSize: CGSize = .zero,
        scaleRange: ClosedRange<CGFloat> = Self.defaultScaleRange,
        nearestSamplingMinimumZoom: CGFloat = Self.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = Self.defaultPixelGridMinimumZoom,
    ) {
        guard scale.isFinite,
            rotation.radians.isFinite,
            backingScale.isFinite, backingScale > 0, (1 / backingScale).isFinite,
            viewportSize.width.isFinite, viewportSize.height.isFinite, viewportSize.width >= 0, viewportSize.height >= 0,
            scaleRange.lowerBound > 0, (1 / scaleRange.lowerBound).isFinite, scaleRange.upperBound.isFinite,
            nearestSamplingMinimumZoom.isFinite, nearestSamplingMinimumZoom > 0,
            pixelGridMinimumZoom.isFinite, pixelGridMinimumZoom > 0
        else { return nil }
        let clamped = min(scaleRange.upperBound, max(scale, scaleRange.lowerBound))
        guard (offset.x / clamped).isFinite, (offset.y / clamped).isFinite else { return nil }
        self.offset = offset
        self.scale = clamped
        self.rotation = Self.normalizedAngle(rotation)
        self.backingScale = backingScale
        self.followsFit = followsFit
        self.viewportSize = viewportSize
        self.scaleRange = scaleRange
        self.nearestSamplingMinimumZoom = nearestSamplingMinimumZoom
        self.pixelGridMinimumZoom = pixelGridMinimumZoom
    }

    public var effectiveBackingScale: CGFloat {
        scale * backingScale
    }

    public var pixelAlignedOffset: CGPoint {
        CGPoint(
            x: (offset.x * backingScale).rounded() / backingScale,
            y: (offset.y * backingScale).rounded() / backingScale,
        )
    }

    public var usesNearestSampling: Bool {
        scale >= nearestSamplingMinimumZoom
    }

    public var showsPixelGrid: Bool {
        scale >= pixelGridMinimumZoom
    }

    public var worldToViewport: CGAffineTransform {
        var transform = CGAffineTransform(translationX: offset.x, y: offset.y)
        if rotation.radians != 0 {
            transform = transform.rotated(by: rotation.radians)
        }
        return transform.scaledBy(x: scale, y: scale)
    }

    public var viewportToWorld: CGAffineTransform {
        let inverseScale = 1 / scale
        var transform = CGAffineTransform(scaleX: inverseScale, y: inverseScale)
        if rotation.radians != 0 {
            transform = transform.rotated(by: -rotation.radians)
        }
        return transform.translatedBy(x: -offset.x, y: -offset.y)
    }

    // --- [NAVIGATION]

    public mutating func pan(by translation: CGSize) {
        let x = offset.x + translation.width
        let y = offset.y + translation.height
        guard x.isFinite, y.isFinite, (x / scale).isFinite, (y / scale).isFinite else { return }
        offset = CGPoint(x: x, y: y)
        followsFit = false
    }

    public mutating func clampOffset(to contentBounds: CGRect, rubberBand: RubberBand? = nil) {
        guard !contentBounds.isEmpty, !contentBounds.isInfinite, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let projected = contentBounds.applying(worldToViewport)
        let centerX = (viewportSize.width - projected.width) / 2 - (projected.minX - offset.x)
        let centerY = (viewportSize.height - projected.height) / 2 - (projected.minY - offset.y)
        let (minX, maxX): (CGFloat, CGFloat) =
            projected.width <= viewportSize.width
            ? (centerX, centerX)
            : (viewportSize.width - projected.maxX + offset.x, -projected.minX + offset.x)
        let (minY, maxY): (CGFloat, CGFloat) =
            projected.height <= viewportSize.height
            ? (centerY, centerY)
            : (viewportSize.height - projected.maxY + offset.y, -projected.minY + offset.y)
        let limits = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        offset =
            if let rubberBand {
                CGPoint(
                    x: Self.bandAxis(offset.x, min: limits.minX, max: limits.maxX, dimension: viewportSize.width, band: rubberBand),
                    y: Self.bandAxis(offset.y, min: limits.minY, max: limits.maxY, dimension: viewportSize.height, band: rubberBand),
                )
            } else {
                CGPoint(x: min(max(offset.x, limits.minX), limits.maxX), y: min(max(offset.y, limits.minY), limits.maxY))
            }
    }

    public mutating func zoom(by multiplier: CGFloat, anchoredAt anchor: CGPoint) {
        guard multiplier > 0 else { return }
        zoom(to: scale * multiplier, anchoredAt: anchor)
    }

    public mutating func zoom(to requestedScale: CGFloat, anchoredAt anchor: CGPoint) {
        guard !requestedScale.isNaN else { return }
        let target = min(scaleRange.upperBound, max(requestedScale, scaleRange.lowerBound))
        guard target != scale, anchor.x.isFinite, anchor.y.isFinite else { return }
        let worldPoint = anchor.applying(viewportToWorld)
        place(worldPoint, at: anchor, scale: target, rotation: rotation, followsFit: false)
    }

    public mutating func rotate(by delta: Angle, anchoredAt anchor: CGPoint) {
        guard delta.radians.isFinite else { return }
        rotate(to: rotation + delta, anchoredAt: anchor)
    }

    public mutating func rotate(to requestedAngle: Angle, anchoredAt anchor: CGPoint) {
        guard requestedAngle.radians.isFinite, anchor.x.isFinite, anchor.y.isFinite else { return }
        let normalized = Self.normalizedAngle(requestedAngle)
        guard normalized != rotation else { return }
        let worldPoint = anchor.applying(viewportToWorld)
        place(worldPoint, at: anchor, scale: scale, rotation: normalized, followsFit: false)
    }

    public mutating func fit(
        _ content: CGRect,
        in bounds: CGRect,
        margin: CGFloat = 0,
        maximumScale: CGFloat = 1,
        follow: Bool = true,
    ) {
        let inset = max(0, margin)
        let available = bounds.insetBy(dx: inset, dy: inset)
        guard !available.isEmpty, !available.isInfinite, !content.isEmpty, !content.isInfinite, maximumScale > 0 else { return }
        let rotatedSize = Self.boundingSize(of: content.size, rotatedBy: rotation)
        guard rotatedSize.width > 0, rotatedSize.height > 0 else { return }
        let fitted = min(available.width / rotatedSize.width, available.height / rotatedSize.height, maximumScale)
        let target = min(scaleRange.upperBound, max(fitted, scaleRange.lowerBound))
        guard place(CGPoint(x: content.midX, y: content.midY), at: CGPoint(x: bounds.midX, y: bounds.midY), scale: target, rotation: rotation, followsFit: follow) else { return }
        viewportSize = bounds.size
    }

    public mutating func resize(
        to newSize: CGSize,
        backingScale newBackingScale: CGFloat,
        contentBounds: CGRect? = nil,
        margin: CGFloat = 0,
        maximumFitScale: CGFloat = 1,
    ) {
        guard newSize.width.isFinite, newSize.height.isFinite, newSize.width >= 0, newSize.height >= 0,
            newBackingScale.isFinite, newBackingScale > 0, (1 / newBackingScale).isFinite
        else { return }
        let previousSize = viewportSize
        backingScale = newBackingScale
        viewportSize = newSize

        if followsFit, let contentBounds, newSize.width > 0, newSize.height > 0 {
            fit(contentBounds, in: CGRect(origin: .zero, size: newSize), margin: margin, maximumScale: maximumFitScale, follow: true)
            return
        }

        guard previousSize.width > 0, previousSize.height > 0, newSize.width > 0, newSize.height > 0, previousSize != newSize else { return }
        let delta = CGSize(width: (newSize.width - previousSize.width) / 2, height: (newSize.height - previousSize.height) / 2)
        let nextX = offset.x + delta.width
        let nextY = offset.y + delta.height
        guard nextX.isFinite, nextY.isFinite, (nextX / scale).isFinite, (nextY / scale).isFinite else { return }
        offset = CGPoint(x: nextX, y: nextY)
    }

    public func isVisible(_ content: CGRect, in bounds: CGRect, margin: CGFloat = 0) -> Bool {
        bounds.insetBy(dx: -margin, dy: -margin).intersects(content.applying(worldToViewport))
    }

    @discardableResult
    private mutating func place(
        _ worldPoint: CGPoint,
        at anchor: CGPoint,
        scale targetScale: CGFloat,
        rotation targetRotation: Angle,
        followsFit: Bool,
    ) -> Bool {
        let linear = CGAffineTransform(rotationAngle: targetRotation.radians).scaledBy(x: targetScale, y: targetScale)
        let rotatedWorld = worldPoint.applying(linear)
        let x = anchor.x - rotatedWorld.x
        let y = anchor.y - rotatedWorld.y
        guard x.isFinite, y.isFinite, (x / targetScale).isFinite, (y / targetScale).isFinite else { return false }
        scale = targetScale
        rotation = targetRotation
        offset = CGPoint(x: x, y: y)
        self.followsFit = followsFit
        return true
    }

    private static func bandAxis(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat, dimension: CGFloat, band: RubberBand) -> CGFloat {
        switch value {
            case ..<lower: lower + band.offset(for: value - lower, dimension: dimension)
            case ...upper: value
            default: upper + band.offset(for: value - upper, dimension: dimension)
        }
    }

    private static func normalizedAngle(_ angle: Angle) -> Angle {
        let twoPi = 2 * Double.pi
        var radians = angle.radians.truncatingRemainder(dividingBy: twoPi)
        if radians > .pi { radians -= twoPi }
        if radians <= -.pi { radians += twoPi }
        return .radians(radians == 0 ? 0 : radians)
    }

    private static func boundingSize(of size: CGSize, rotatedBy angle: Angle) -> CGSize {
        let cosAngle = abs(cos(angle.radians))
        let sinAngle = abs(sin(angle.radians))
        return CGSize(
            width: size.width * cosAngle + size.height * sinAngle,
            height: size.width * sinAngle + size.height * cosAngle,
        )
    }
}

public struct DecelerationCurve: Equatable, Sendable {
    public static let defaultRate: Double = 0.998
    public static let defaultStopThreshold: Double = 0.5

    public let initialVelocity: CGVector
    public let decelerationRate: Double
    public let stopThreshold: Double
    private let decayConstant: Double
    public let duration: TimeInterval

    public init(
        initialVelocity: CGVector,
        decelerationRate: Double = Self.defaultRate,
        stopThreshold: Double = Self.defaultStopThreshold,
    ) {
        let velocity = CGVector(
            dx: initialVelocity.dx.isFinite ? initialVelocity.dx : 0,
            dy: initialVelocity.dy.isFinite ? initialVelocity.dy : 0,
        )
        let rate = decelerationRate.isFinite && decelerationRate > 0 && decelerationRate < 1 ? decelerationRate : Self.defaultRate
        let stop = stopThreshold.isFinite && stopThreshold > 0 ? stopThreshold : Self.defaultStopThreshold
        let lambda = -1000.0 * log(rate)
        let speed = hypot(velocity.dx, velocity.dy)
        self.initialVelocity = velocity
        self.decelerationRate = rate
        self.stopThreshold = stop
        self.decayConstant = lambda
        self.duration = speed > stop ? max(0, log(speed / stop) / lambda) : 0
    }

    public var totalDisplacement: CGSize {
        guard decayConstant > 0, duration > 0 else { return .zero }
        return CGSize(width: initialVelocity.dx / decayConstant, height: initialVelocity.dy / decayConstant)
    }

    public func velocity(at elapsed: TimeInterval) -> CGVector {
        guard elapsed.isFinite, elapsed >= 0, elapsed < duration else { return .zero }
        let factor = exp(-decayConstant * elapsed)
        return CGVector(dx: initialVelocity.dx * factor, dy: initialVelocity.dy * factor)
    }

    public func displacement(at elapsed: TimeInterval) -> CGSize {
        guard elapsed.isFinite, elapsed > 0, duration > 0 else { return .zero }
        guard elapsed < duration else { return totalDisplacement }
        let factor = (1.0 - exp(-decayConstant * elapsed)) / decayConstant
        return CGSize(width: initialVelocity.dx * factor, height: initialVelocity.dy * factor)
    }
}

public struct LogZoomSpring: Equatable, Sendable {
    public let startScale: CGFloat
    public let targetScale: CGFloat
    public let anchor: CGPoint
    public let initialLogVelocity: Double
    public let spring: Spring
    public let settlingDuration: TimeInterval
    private let logDelta: Double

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
        let delta = log(targetScale / startScale)
        self.startScale = startScale
        self.targetScale = targetScale
        self.anchor = anchor
        self.initialLogVelocity = initialLogVelocity
        self.spring = spring
        self.logDelta = delta
        self.settlingDuration =
            abs(delta) < 1e-6 && abs(initialLogVelocity) < 1e-4
            ? 0
            : spring.settlingDuration(target: delta, initialVelocity: initialLogVelocity, epsilon: 1e-4)
    }

    public func scale(at elapsed: TimeInterval) -> CGFloat {
        guard elapsed.isFinite, elapsed > 0 else { return startScale }
        guard elapsed < settlingDuration else { return targetScale }
        let offset = spring.value(target: logDelta, initialVelocity: initialLogVelocity, time: elapsed)
        return startScale * exp(offset)
    }

    public func isSettled(at elapsed: TimeInterval) -> Bool {
        !elapsed.isFinite || elapsed >= settlingDuration
    }
}

public enum CanvasWheelSequence: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        case pan
        case zoom
    }

    case idle
    case direct(Mode)
    case released(Mode)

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
