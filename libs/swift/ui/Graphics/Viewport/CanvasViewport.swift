public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum CanvasCoordinateSpace: Hashable {
    case viewport

    static var named: NamedCoordinateSpace { .named(Self.viewport) }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct PresentedViewport: Equatable, Sendable {
    public let offset: CGPoint
    public let scale: CGFloat
    public let rotation: Angle
    public let backingScale: CGFloat
    public let followsFit: Bool
    public let usesNearestSampling: Bool
    public let showsPixelGrid: Bool
    public let worldToViewport: CGAffineTransform
    public let viewportToWorld: CGAffineTransform

    public var effectiveBackingScale: CGFloat {
        scale * backingScale
    }

    public var pixelAlignedOffset: CGPoint {
        CGPoint(
            x: (offset.x * backingScale).rounded() / backingScale,
            y: (offset.y * backingScale).rounded() / backingScale,
        )
    }
}

public struct CanvasViewport: Equatable, Sendable {
    // --- [CONSTANTS]

    public static let defaultScaleRange: ClosedRange<CGFloat> = 0.001...32
    public static let nearestSamplingThreshold: CGFloat = 2.0
    public static let pixelGridThreshold: CGFloat = 8.0

    // --- [TRANSFORM]

    public private(set) var offset: CGPoint
    public private(set) var scale: CGFloat
    public private(set) var rotation: Angle
    public private(set) var backingScale: CGFloat
    public private(set) var followsFit: Bool
    public private(set) var viewportSize: CGSize
    public let scaleRange: ClosedRange<CGFloat>

    public init() {
        offset = .zero
        scale = 1
        rotation = .zero
        backingScale = 1
        followsFit = false
        viewportSize = .zero
        scaleRange = Self.defaultScaleRange
    }

    public init?(
        offset: CGPoint = .zero,
        scale: CGFloat = 1,
        rotation: Angle = .zero,
        backingScale: CGFloat = 1,
        followsFit: Bool = false,
        viewportSize: CGSize = .zero,
        scaleRange: ClosedRange<CGFloat> = Self.defaultScaleRange,
    ) {
        guard scale.isFinite,
            rotation.radians.isFinite,
            backingScale.isFinite, backingScale > 0, (1 / backingScale).isFinite,
            viewportSize.width.isFinite, viewportSize.height.isFinite, viewportSize.width >= 0, viewportSize.height >= 0,
            scaleRange.lowerBound > 0, (1 / scaleRange.lowerBound).isFinite, scaleRange.upperBound.isFinite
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
    }

    public var effectiveBackingScale: CGFloat {
        scale * backingScale
    }

    public var usesNearestSampling: Bool {
        scale >= Self.nearestSamplingThreshold
    }

    public var showsPixelGrid: Bool {
        scale >= Self.pixelGridThreshold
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

    public var presented: PresentedViewport {
        PresentedViewport(
            offset: offset,
            scale: scale,
            rotation: rotation,
            backingScale: backingScale,
            followsFit: followsFit,
            usesNearestSampling: usesNearestSampling,
            showsPixelGrid: showsPixelGrid,
            worldToViewport: worldToViewport,
            viewportToWorld: viewportToWorld,
        )
    }

    // --- [NAVIGATION]

    public mutating func pan(by translation: CGSize) {
        let x = offset.x + translation.width
        let y = offset.y + translation.height
        guard x.isFinite, y.isFinite, (x / scale).isFinite, (y / scale).isFinite else { return }
        offset = CGPoint(x: x, y: y)
        followsFit = false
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
