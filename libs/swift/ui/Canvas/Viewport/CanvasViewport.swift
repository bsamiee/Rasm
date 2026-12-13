public import AppKit
public import CoreGraphics
internal import Desktop
internal import Foundation
public import Interface
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum CanvasCoordinateSpace: Hashable { case viewport }

public enum CanvasZoomAction: CaseIterable, Hashable, Sendable {
    case zoomIn
    case zoomOut
    case fit
    case resetRotation

    var controls: (id: CommandID, title: LocalizedStringResource, symbol: String) {
        switch self {
        case .zoomIn: ("canvas.zoom-in", .init("Zoom In", bundle: .module), "plus.magnifyingglass")
        case .zoomOut: ("canvas.zoom-out", .init("Zoom Out", bundle: .module), "minus.magnifyingglass")
        case .fit: ("canvas.fit", .init("Zoom to Fit", bundle: .module), "arrow.up.left.and.arrow.down.right")
        case .resetRotation: ("canvas.reset-rotation", .init("Reset Rotation", bundle: .module), "arrow.counterclockwise")
        }
    }

    func applying(to viewport: CanvasViewport, in bounds: CGRect, content: CGRect?, fit: CanvasFit, step: CGFloat) -> CanvasViewport {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return switch self {
        case .zoomIn: viewport.transformed(by: step, rotation: .zero, anchoredAt: center)
        case .zoomOut: viewport.transformed(by: 1 / step, rotation: .zero, anchoredAt: center)
        case .fit: content.flatMap { viewport.fitted(to: $0, in: bounds, policy: fit) } ?? viewport
        case .resetRotation: viewport.transformed(to: viewport.scale, rotation: .zero, anchoredAt: center)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasFit: Equatable, Sendable {
    public let margin: CGFloat
    public let maximumScale: CGFloat

    public init(margin: CGFloat = 0, maximumScale: CGFloat = 1) {
        self.margin = margin
        self.maximumScale = maximumScale
    }
}

public struct CanvasZoomShortcuts: Sendable {
    public let window: [CanvasZoomAction: KeyboardShortcut]
    public let focused: [CanvasZoomAction: [KeyboardShortcut]]

    public init(
        window: [CanvasZoomAction: KeyboardShortcut] = [.zoomIn: KeyboardShortcut("="), .zoomOut: KeyboardShortcut("-"), .fit: KeyboardShortcut("0")],
        focused: [CanvasZoomAction: [KeyboardShortcut]] = [
            .zoomIn: [KeyboardShortcut("=", modifiers: []), KeyboardShortcut("+", modifiers: .shift), KeyboardShortcut("+", modifiers: [])], .zoomOut: [KeyboardShortcut("-", modifiers: [])],
            .fit: [KeyboardShortcut("0", modifiers: [])]
        ]
    ) {
        self.window = window
        self.focused = focused
    }
}

public struct CanvasViewport: Equatable, Sendable {
    // --- [CONFIGURATION]

    public static let defaultScaleRange: ClosedRange<CGFloat> = 0.001...32
    public static let defaultNearestSamplingMinimumZoom: CGFloat = 2
    public static let defaultPixelGridMinimumZoom: CGFloat = 8

    public let scaleRange: ClosedRange<CGFloat>
    public let nearestSamplingMinimumZoom: CGFloat
    public let pixelGridMinimumZoom: CGFloat

    // --- [TRANSFORM]

    public private(set) var offset: CGPoint
    public private(set) var scale: CGFloat
    public private(set) var rotation: Angle
    public private(set) var backingScale: CGFloat
    public private(set) var followsFit: Bool
    public private(set) var viewportSize: CGSize

    public init() {
        offset = .zero
        scale = 1
        rotation = .zero
        backingScale = 1
        followsFit = false
        viewportSize = .zero
        scaleRange = Self.defaultScaleRange
        nearestSamplingMinimumZoom = Self.defaultNearestSamplingMinimumZoom
        pixelGridMinimumZoom = Self.defaultPixelGridMinimumZoom
    }

    public init?(
        offset: CGPoint = .zero, scale: CGFloat = 1, rotation: Angle = .zero, backingScale: CGFloat = 1, followsFit: Bool = false, viewportSize: CGSize = .zero,
        scaleRange: ClosedRange<CGFloat> = Self.defaultScaleRange, nearestSamplingMinimumZoom: CGFloat = Self.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = Self.defaultPixelGridMinimumZoom
    ) {
        let target = min(max(scale, scaleRange.lowerBound), scaleRange.upperBound)
        let usableScale = scale.isFinite && scaleRange.lowerBound > 0 && (1 / scaleRange.lowerBound).isFinite && scaleRange.upperBound.isFinite
        let usableDisplay = rotation.radians.isFinite && backingScale > 0 && (1 / backingScale).isFinite && (target * backingScale).isFinite
        let usableThresholds = nearestSamplingMinimumZoom.isFinite && nearestSamplingMinimumZoom > 0 && pixelGridMinimumZoom.isFinite && pixelGridMinimumZoom > 0
        switch viewportSize {
        case let size where size.isFinite && size.width >= 0 && size.height >= 0 && usableScale && usableDisplay && usableThresholds && (offset.x / target).isFinite && (offset.y / target).isFinite:
            self.offset = offset
            self.scale = target
            self.rotation = Self.normalizedAngle(rotation)
            self.backingScale = backingScale
            self.followsFit = followsFit
            self.viewportSize = viewportSize
            self.scaleRange = scaleRange
            self.nearestSamplingMinimumZoom = nearestSamplingMinimumZoom
            self.pixelGridMinimumZoom = pixelGridMinimumZoom
        default: return nil
        }
    }

    public var bounds: CGRect { CGRect(origin: .zero, size: viewportSize) }

    var center: CGPoint { CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2) }

    public var effectiveBackingScale: CGFloat { scale * backingScale }

    public var pixelAlignedOffset: CGPoint { offset.pixelAligned(scale: backingScale) }

    public var usesNearestSampling: Bool { scale >= nearestSamplingMinimumZoom }

    public var showsPixelGrid: Bool { scale >= pixelGridMinimumZoom }

    public var worldToViewport: CGAffineTransform { CGAffineTransform(translationX: offset.x, y: offset.y).rotated(by: rotation.radians).scaledBy(x: scale, y: scale) }

    public var viewportToWorld: CGAffineTransform { CGAffineTransform(scaleX: 1 / scale, y: 1 / scale).rotated(by: -rotation.radians).translatedBy(x: -offset.x, y: -offset.y) }

    // --- [NAVIGATION]

    public mutating func pan(by translation: CGSize) { self = translated(by: translation) }

    public mutating func clampOffset(to contentBounds: CGRect, rubberBand: RubberBand? = nil) { self = constrained(to: contentBounds, rubberBand: rubberBand) }

    public mutating func zoom(by multiplier: CGFloat, anchoredAt anchor: CGPoint) { self = transformed(by: multiplier, rotation: .zero, anchoredAt: anchor) }

    public mutating func zoom(to requestedScale: CGFloat, anchoredAt anchor: CGPoint) { self = transformed(to: requestedScale, rotation: rotation, anchoredAt: anchor) }

    public mutating func rotate(by delta: Angle, anchoredAt anchor: CGPoint) { self = transformed(by: 1, rotation: delta, anchoredAt: anchor) }

    public mutating func rotate(to requestedAngle: Angle, anchoredAt anchor: CGPoint) { self = transformed(to: scale, rotation: requestedAngle, anchoredAt: anchor) }

    public mutating func fit(_ content: CGRect, in bounds: CGRect, margin: CGFloat = 0, maximumScale: CGFloat = 1, follow: Bool = true) {
        self = fitted(to: content, in: bounds, policy: CanvasFit(margin: margin, maximumScale: maximumScale), follow: follow) ?? self
    }

    public mutating func resize(to newSize: CGSize, backingScale newBackingScale: CGFloat, contentBounds: CGRect? = nil, margin: CGFloat = 0, maximumFitScale: CGFloat = 1) {
        self = resized(to: newSize, backingScale: newBackingScale, contentBounds: contentBounds, fit: CanvasFit(margin: margin, maximumScale: maximumFitScale))
    }

    func resized(to newSize: CGSize, backingScale newBackingScale: CGFloat, contentBounds: CGRect?, fit: CanvasFit) -> Self {
        let resized = replacing(backingScale: newBackingScale, viewportSize: newSize)
        let delta = CGSize(width: (newSize.width - viewportSize.width) / 2, height: (newSize.height - viewportSize.height) / 2)
        return switch (resized, followsFit ? contentBounds : nil) {
        case (let resized?, let content?): resized.fitted(to: content, in: resized.bounds, policy: fit, follow: true) ?? resized
        case (let resized?, nil) where viewportSize.width > 0 && viewportSize.height > 0 && newSize.width > 0 && newSize.height > 0: resized.translated(by: delta, followsFit: followsFit)
        case (let resized?, nil): resized
        case (nil, _): self
        }
    }

    public func isVisible(_ content: CGRect, in bounds: CGRect, margin: CGFloat = 0) -> Bool { bounds.insetBy(dx: -margin, dy: -margin).intersects(content.applying(worldToViewport)) }

    func transformed(by multiplier: CGFloat, rotation delta: Angle, anchoredAt anchor: CGPoint) -> Self {
        multiplier > 0 ? transformed(to: scale * multiplier, rotation: rotation + delta, anchoredAt: anchor) : self
    }

    func translated(by translation: CGSize, followsFit: Bool = false) -> Self {
        let next = CGPoint(x: offset.x + translation.width, y: offset.y + translation.height)
        return next == offset ? self : replacing(offset: next, followsFit: followsFit) ?? self
    }

    func constrained(to contentBounds: CGRect?, rubberBand: RubberBand? = nil) -> Self {
        let clamped = offsetLimits(for: contentBounds)?.clamped(offset)
        return clamped.map { boundary in
            let position = CGPoint(
                x: boundary.x + (rubberBand?.offset(for: offset.x - boundary.x, dimension: viewportSize.width) ?? 0),
                y: boundary.y + (rubberBand?.offset(for: offset.y - boundary.y, dimension: viewportSize.height) ?? 0))
            return replacing(offset: position) ?? self
        } ?? self
    }

    func removingRubberBand(_ rubberBand: RubberBand?, within contentBounds: CGRect?) -> Self {
        switch (rubberBand, offsetLimits(for: contentBounds)?.clamped(offset)) {
        case (let rubberBand?, let boundary?) where boundary != offset:
            let delta = CGSize(
                width: rubberBand.inverseOffset(for: offset.x - boundary.x, dimension: viewportSize.width) - (offset.x - boundary.x),
                height: rubberBand.inverseOffset(for: offset.y - boundary.y, dimension: viewportSize.height) - (offset.y - boundary.y))
            return translated(by: delta)
        default: return self
        }
    }

    struct OffsetLimits {
        let x: ClosedRange<CGFloat>
        let y: ClosedRange<CGFloat>

        func clamped(_ offset: CGPoint) -> CGPoint { CGPoint(x: min(x.upperBound, max(x.lowerBound, offset.x)), y: min(y.upperBound, max(y.lowerBound, offset.y))) }
    }

    func offsetLimits(for contentBounds: CGRect?) -> OffsetLimits? {
        switch contentBounds {
        case let content? where !content.isEmpty && !content.isInfinite && viewportSize.width > 0 && viewportSize.height > 0:
            let projected = content.applying(CGAffineTransform(rotationAngle: rotation.radians).scaledBy(x: scale, y: scale))
            switch (
                Self.offsetRange(contentStart: projected.minX, contentLength: projected.width, viewportLength: viewportSize.width),
                Self.offsetRange(contentStart: projected.minY, contentLength: projected.height, viewportLength: viewportSize.height)
            ) {
            case (let x?, let y?): return OffsetLimits(x: x, y: y)
            default: return nil
            }
        default: return nil
        }
    }

    private static func offsetRange(contentStart: CGFloat, contentLength: CGFloat, viewportLength: CGFloat) -> ClosedRange<CGFloat>? {
        let gap = viewportLength - contentLength
        let upper = gap > 0 ? gap / 2 - contentStart : -contentStart
        let lower = gap > 0 ? upper : gap - contentStart
        return lower.isFinite && upper.isFinite ? lower...upper : nil
    }

    func transformed(to requestedScale: CGFloat, rotation requestedRotation: Angle, anchoredAt anchor: CGPoint) -> Self {
        let targetScale = min(max(requestedScale, scaleRange.lowerBound), scaleRange.upperBound)
        let targetRotation = Self.normalizedAngle(requestedRotation)
        return requestedScale.isNaN || !requestedRotation.radians.isFinite || (targetScale == scale && targetRotation == rotation)
            ? self : placing(anchor.applying(viewportToWorld), at: anchor, scale: targetScale, rotation: targetRotation, followsFit: false) ?? self
    }

    func fitted(to content: CGRect, in bounds: CGRect, policy: CanvasFit, follow: Bool = true) -> Self? {
        let rotationTransform = CGAffineTransform(rotationAngle: rotation.radians)
        let rotated = CGRect(origin: .zero, size: content.size).applying(rotationTransform).size
        let inset = policy.margin.isFinite ? max(0, policy.margin) : 0
        let available = CGSize(width: bounds.width - 2 * inset, height: bounds.height - 2 * inset)
        let requestedScale = min(max(0, available.width) / rotated.width, max(0, available.height) / rotated.height, policy.maximumScale)
        let fitted = min(max(requestedScale, scaleRange.lowerBound), scaleRange.upperBound)
        return bounds.isEmpty || bounds.isInfinite || !bounds.size.isFinite || content.isEmpty || content.isInfinite || !content.size.isFinite || policy.maximumScale.isNaN || policy.maximumScale <= 0
            ? nil
            : placing(CGPoint(x: content.midX, y: content.midY), at: CGPoint(x: bounds.midX, y: bounds.midY), scale: fitted, rotation: rotation, followsFit: follow)?.replacing(
                viewportSize: bounds.size)
    }

    func placing(_ world: CGPoint, at anchor: CGPoint, scale: CGFloat, rotation: Angle, followsFit: Bool) -> Self? {
        let projected = world.applying(CGAffineTransform(rotationAngle: rotation.radians).scaledBy(x: scale, y: scale))
        return replacing(offset: CGPoint(x: anchor.x - projected.x, y: anchor.y - projected.y), scale: scale, rotation: rotation, followsFit: followsFit)
    }

    private func replacing(offset: CGPoint? = nil, scale: CGFloat? = nil, rotation: Angle? = nil, backingScale: CGFloat? = nil, followsFit: Bool? = nil, viewportSize: CGSize? = nil) -> Self? {
        Self(
            offset: offset ?? self.offset, scale: scale ?? self.scale, rotation: rotation ?? self.rotation, backingScale: backingScale ?? self.backingScale, followsFit: followsFit ?? self.followsFit,
            viewportSize: viewportSize ?? self.viewportSize, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom)
    }

    private static func normalizedAngle(_ angle: Angle) -> Angle {
        let full = 2 * Double.pi
        let radians = angle.radians.truncatingRemainder(dividingBy: full)
        return .radians(radians > .pi ? radians - full : (radians <= -.pi ? radians + full : radians))
    }
}

struct CanvasCoast: Equatable, Sendable {
    private let initialVelocity: CGVector
    private let curve: DecelerationCurve
    let duration: TimeInterval

    init(initialVelocity: CGVector, rate: Double = DecelerationCurve.defaultRate, stopThreshold: Double = 0.5) {
        let vector = initialVelocity.finiteOrZero
        let curve = DecelerationCurve(rate: rate)
        self.initialVelocity = vector
        self.curve = curve
        duration = curve.duration(initialVelocity: hypot(vector.dx, vector.dy), stopThreshold: stopThreshold)
    }

    var totalDisplacement: CGSize { displacement(at: duration) }

    func velocity(at elapsed: TimeInterval) -> CGVector {
        elapsed.isFinite && elapsed >= 0 && elapsed < duration ? CGVector(dx: curve.velocity(initialVelocity.dx, at: elapsed), dy: curve.velocity(initialVelocity.dy, at: elapsed)) : .zero
    }

    func displacement(at elapsed: TimeInterval) -> CGSize {
        let time = elapsed.isNaN ? 0 : min(duration, max(0, elapsed))
        return CGSize(width: curve.displacement(initialVelocity.dx, at: time), height: curve.displacement(initialVelocity.dy, at: time))
    }

    func arrival(at displacement: CGFloat, along axis: Axis) -> (time: TimeInterval, velocity: CGFloat)? {
        let velocity = axis == .horizontal ? initialVelocity.dx : initialVelocity.dy
        let total = curve.totalDisplacement(velocity)
        let fraction = displacement / total
        switch fraction {
        case 0..<1:
            let time = -log1p(-fraction) * (total / velocity)
            return time < duration ? (time, curve.velocity(velocity, at: time)) : nil
        default: return nil
        }
    }
}

struct LogZoomSpring: Equatable, Sendable {
    let startScale: CGFloat
    let targetScale: CGFloat
    let anchor: CGPoint
    let initialLogVelocity: Double
    let spring: Spring
    let settlingDuration: TimeInterval
    private let logDelta: Double

    init?(startScale: CGFloat, targetScale: CGFloat, anchor: CGPoint, initialLogVelocity: Double = 0, spring: Spring = .snappy) {
        switch (startScale, targetScale) {
        case (let startScale, let targetScale) where startScale.isFinite && startScale > 0 && targetScale.isFinite && targetScale > 0 && anchor.isFinite && initialLogVelocity.isFinite:
            let delta = log(targetScale) - log(startScale)
            self.startScale = startScale
            self.targetScale = targetScale
            self.anchor = anchor
            self.initialLogVelocity = initialLogVelocity
            self.spring = spring
            logDelta = delta
            settlingDuration = abs(delta) < 1e-6 && abs(initialLogVelocity) < 1e-4 ? 0 : spring.settlingDuration(target: delta, initialVelocity: initialLogVelocity, epsilon: 1e-4)
        default: return nil
        }
    }

    func scale(at elapsed: TimeInterval) -> CGFloat {
        switch elapsed {
        case ..<settlingDuration where elapsed.isFinite && elapsed > 0: exp(log(startScale) + spring.value(target: logDelta, initialVelocity: initialLogVelocity, time: elapsed))
        case _ where isSettled(at: elapsed): targetScale
        default: startScale
        }
    }

    func isSettled(at elapsed: TimeInterval) -> Bool { !elapsed.isFinite || elapsed >= settlingDuration }
}

public struct CanvasWheelPolicy: Equatable, Sendable {
    public enum ZoomDirection: Equatable, Sendable {
        case scrolling
        case physical
    }

    public static let defaultPanPointsPerLine = CGSize(width: 10, height: 10)
    public static let defaultZoomPointsPerLine: CGFloat = 10
    public static let defaultZoomDistance: CGFloat = 100
    public static let standard = Self()

    public let zoomModifiers: NSEvent.ModifierFlags
    public let panPointsPerLine: CGSize
    public let zoomPointsPerLine: CGFloat
    public let zoomDistance: CGFloat
    public let zoomDirection: ZoomDirection

    public init(
        zoomModifiers: NSEvent.ModifierFlags = [.command, .control], panPointsPerLine: CGSize = Self.defaultPanPointsPerLine, zoomPointsPerLine: CGFloat = Self.defaultZoomPointsPerLine,
        zoomDistance: CGFloat = Self.defaultZoomDistance, zoomDirection: ZoomDirection = .physical
    ) {
        self.zoomModifiers = zoomModifiers
        self.panPointsPerLine = CGSize(width: panPointsPerLine.width.isFinite ? max(0, panPointsPerLine.width) : 0, height: panPointsPerLine.height.isFinite ? max(0, panPointsPerLine.height) : 0)
        self.zoomPointsPerLine = zoomPointsPerLine.isFinite ? max(0, zoomPointsPerLine) : 0
        self.zoomDistance = zoomDistance.isFinite && zoomDistance > 0 ? zoomDistance : Self.defaultZoomDistance
        self.zoomDirection = zoomDirection
    }
}

enum CanvasWheelMode: Equatable, Sendable {
    case pan
    case zoom(anchor: CGPoint)

    init(_ sample: WheelEvent, at anchor: CGPoint, policy: CanvasWheelPolicy) { self = sample.modifiers.isDisjoint(with: policy.zoomModifiers) ? .pan : .zoom(anchor: anchor) }

    func applying(_ sample: WheelEvent, to viewport: CanvasViewport, policy: CanvasWheelPolicy) -> CanvasViewport {
        switch (self, sample.hasMotion && !sample.timing.phase.contains(.cancelled)) {
        case (.pan, true):
            let delta = sample.points(lineSize: policy.panPointsPerLine)
            return viewport.translated(by: CGSize(width: delta.dx, height: delta.dy))
        case (.zoom(let anchor), true) where !sample.timing.isMomentum:
            let delta = sample.unit == .points ? sample.delta.dy : sample.delta.dy * policy.zoomPointsPerLine
            let direction = policy.zoomDirection == .physical && sample.isDirectionInvertedFromDevice ? -delta : delta
            let multiplier = exp(direction / policy.zoomDistance)
            let scale = multiplier == 0 ? viewport.scaleRange.lowerBound : viewport.scale * multiplier
            return viewport.transformed(to: scale, rotation: viewport.rotation, anchoredAt: anchor)
        case (.pan, false), (.zoom, _): return viewport
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace { public static var canvasViewport: Self { .named(CanvasCoordinateSpace.viewport) } }
