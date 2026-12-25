public import AppKit
public import CoreGraphics
public import Desktop
internal import Foundation
public import Interface
internal import MemberwiseInit
internal import Pointer
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private enum CanvasCoordinateSpace: Hashable { case viewport }

public enum CanvasZoomAction: CaseIterable, Hashable, Sendable {
    case zoomIn
    case zoomOut
    case fit
    case resetRotation

    var controls: (id: Command.ID, title: LocalizedStringResource, symbol: String) {
        switch self {
        case .zoomIn: ("canvas.zoom-in", .init("Zoom In", bundle: .module), "plus.magnifyingglass")
        case .zoomOut: ("canvas.zoom-out", .init("Zoom Out", bundle: .module), "minus.magnifyingglass")
        case .fit: ("canvas.fit", .init("Zoom to Fit", bundle: .module), "arrow.up.left.and.arrow.down.right")
        case .resetRotation: ("canvas.reset-rotation", .init("Reset Rotation", bundle: .module), "arrow.counterclockwise")
        }
    }

    func isAvailable(in navigation: CanvasNavigation) -> Bool {
        switch self {
        case .zoomIn, .zoomOut, .fit: navigation.contains(.magnify)
        case .resetRotation: navigation.contains(.rotate)
        }
    }

    public func applying(
        to viewport: CanvasViewport, in bounds: CGRect? = nil, content: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = CanvasFit(),
        step: CGFloat = CanvasStyle.standard.zoomStepFactor, anchor: CGPoint? = nil
    ) -> CanvasViewport {
        let bounds = bounds ?? viewport.bounds
        let defaultAnchor = CGPoint(x: bounds.midX, y: bounds.midY)
        let resolvedAnchor = anchor.flatMap { point in point.isFinite ? point : nil } ?? defaultAnchor
        let factor = step.isFinite && step > 1 ? step : 1
        let target =
            switch self {
            case .zoomIn: viewport.transformed(anchoredAt: resolvedAnchor, by: factor)
            case .zoomOut: viewport.transformed(anchoredAt: resolvedAnchor, by: 1 / factor)
            case .fit: content.flatMap { viewport.fitted(to: $0, in: bounds, policy: fit) } ?? viewport
            case .resetRotation: viewport.transformed(to: viewport.scale, anchoredAt: resolvedAnchor, rotation: .zero)
            }
        return target.constrained(to: limits.region(around: content), in: bounds)
    }
}

@MemberwiseInit(.public) public struct CanvasFit: Equatable, Sendable {
    public var margin: CGFloat = 0
    public var maximumScale: CGFloat = 1
    public var followsContent: Bool = true
}

public enum CanvasLimits: Equatable, Sendable {
    case content
    case bounds(CGRect)
    case unlimited

    func region(around content: CGRect?) -> CGRect? {
        switch self {
        case .content: content
        case .bounds(let region): region
        case .unlimited: nil
        }
    }
}

@MemberwiseInit(.public) public struct CanvasZoomShortcuts: Sendable {
    public var window: [CanvasZoomAction: KeyboardShortcut] = [.zoomIn: KeyboardShortcut("="), .zoomOut: KeyboardShortcut("-"), .fit: KeyboardShortcut("0")]
    public var focused: [CanvasZoomAction: [KeyboardShortcut]] = [
        .zoomIn: [KeyboardShortcut("=", modifiers: []), KeyboardShortcut("+", modifiers: .shift), KeyboardShortcut("+", modifiers: [])], .zoomOut: [KeyboardShortcut("-", modifiers: [])],
        .fit: [KeyboardShortcut("0", modifiers: [])], .resetRotation: [KeyboardShortcut("r", modifiers: .shift)]
    ]

    func action(for key: KeyEquivalent, _ modifiers: EventModifiers) -> CanvasZoomAction? {
        CanvasZoomAction.allCases.first { action in focused[action]?.contains { shortcut in shortcut.key == key && [modifiers, modifiers.chord].contains(shortcut.modifiers) } == true }
    }
}

public struct CanvasViewport: Equatable, Sendable {
    struct OffsetLimits {
        let x: ClosedRange<CGFloat>
        let y: ClosedRange<CGFloat>

        func clamped(_ offset: CGPoint) -> CGPoint { CGPoint(x: min(x.upperBound, max(x.lowerBound, offset.x)), y: min(y.upperBound, max(y.lowerBound, offset.y))) }
    }

    public struct Heading: Equatable, Sendable {
        public let offset: CGPoint
        public let scale: CGFloat
        public let rotation: Angle
        public let followsFit: Bool
    }

    public static let defaultScaleRange: ClosedRange<CGFloat> = 0.001...32
    public static let defaultNearestSamplingMinimumZoom: CGFloat = 2
    public static let defaultPixelGridMinimumZoom: CGFloat = 8

    public let scaleRange: ClosedRange<CGFloat>
    public let nearestSamplingMinimumZoom: CGFloat
    public let pixelGridMinimumZoom: CGFloat

    public private(set) var offset: CGPoint
    public private(set) var scale: CGFloat
    public private(set) var rotation: Angle
    public private(set) var backingScale: CGFloat
    public private(set) var followsFit: Bool
    public private(set) var viewportSize: CGSize
    public private(set) var heading: Heading?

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

    var destination: Self? {
        viewportSize.isPositiveFinite ? heading.flatMap { heading in replacing(offset: heading.offset, scale: heading.scale, rotation: heading.rotation, followsFit: heading.followsFit) } : nil
    }

    public var region: CanvasRegion { CanvasRegion(self) }

    fileprivate func replacing(offset: CGPoint? = nil, scale: CGFloat? = nil, rotation: Angle? = nil, backingScale: CGFloat? = nil, followsFit: Bool? = nil, viewportSize: CGSize? = nil) -> Self? {
        Self(
            offset: offset ?? self.offset, scale: scale ?? self.scale, rotation: rotation ?? self.rotation, backingScale: backingScale ?? self.backingScale, followsFit: followsFit ?? self.followsFit,
            viewportSize: viewportSize ?? self.viewportSize, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom)
    }

    private static func normalizedAngle(_ angle: Angle) -> Angle {
        let full = 2 * Double.pi
        let radians = angle.radians.truncatingRemainder(dividingBy: full)
        return .radians(radians > .pi ? radians - full : (radians <= -.pi ? radians + full : radians))
    }

    // --- [VISIBILITY]

    public func visibleWorldBounds(in bounds: CGRect? = nil, margin: CGFloat = 0) -> CGRect {
        let viewportRect = bounds ?? self.bounds
        let padding = margin.isFinite ? max(0, margin) : 0
        let projected = viewportRect.insetBy(dx: -padding, dy: -padding).applying(viewportToWorld)
        return viewportRect.isFiniteNonEmpty && projected.origin.isFinite && projected.size.isFinite && projected.maxX.isFinite && projected.maxY.isFinite ? projected.standardized : .null
    }

    public func isVisible(_ content: CGRect, in bounds: CGRect? = nil, margin: CGFloat = 0) -> Bool {
        (bounds ?? self.bounds).insetBy(dx: -margin, dy: -margin).intersects(content.applying(worldToViewport))
    }

    // --- [PIXELS]

    public var worldToDrawable: CGAffineTransform { worldToViewport.concatenating(CGAffineTransform(scaleX: backingScale, y: backingScale)) }

    public func drawablePixels(changing world: CGRect?, since previous: Self?) -> CGRect {
        let drawable = CGRect(x: 0, y: 0, width: (viewportSize.width * backingScale).rounded(.up), height: (viewportSize.height * backingScale).rounded(.up))
        let changed = previous == self ? world : nil
        let projected = changed?.applying(worldToDrawable) ?? .infinite
        return switch projected {
        case _ where changed?.isNull == true: .null
        case let pixels where pixels.isFiniteNonEmpty: pixels.integral.intersection(drawable)
        default: drawable
        }
    }

    // --- [TRANSFORMS]

    public func flying(to target: Self) -> Self {
        var next = self
        next.heading = Heading(offset: target.offset, scale: target.scale, rotation: target.rotation, followsFit: target.followsFit)
        return next.destination == settled ? settled : next
    }

    public var settled: Self {
        var next = self
        next.heading = nil
        return next
    }

    func magnifying(at anchor: CGPoint, onto subject: CGRect?, content: CGRect?, fit: CanvasFit, style: CanvasStyle) -> Self {
        let whole = content.flatMap { fitted(to: $0, policy: fit) }
        let base = whole?.scale ?? min(max(1, scaleRange.lowerBound), scaleRange.upperBound)
        let closer = base * max(1, style.smartZoomFactor)
        return switch scale > base * max(1, style.smartZoomTolerance) {
        case true: whole ?? transformed(to: base, anchoredAt: anchor)
        case false:
            subject.flatMap { fitted(to: $0, policy: CanvasFit(margin: fit.margin, maximumScale: max(fit.maximumScale, closer), followsContent: false)) } ?? transformed(to: closer, anchoredAt: anchor)
        }
    }

    public func resized(to newSize: CGSize, backingScale newBackingScale: CGFloat, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = CanvasFit()) -> Self {
        replacing(backingScale: newBackingScale, viewportSize: newSize).map { resized in
            let delta = CGSize(width: resized.center.x - center.x, height: resized.center.y - center.y)
            let adjusted =
                switch (followsFit, contentBounds) {
                case (true, let content?): resized.fitted(to: content, policy: fit) ?? resized
                case _ where viewportSize.isPositiveFinite && newSize.isPositiveFinite: resized.translated(by: delta, followsFit: followsFit)
                default: resized
                }
            let settled = adjusted.constrained(to: limits.region(around: contentBounds))
            var underway = settled
            underway.heading = heading
            let refitted = heading?.followsFit == true ? contentBounds.flatMap { content in settled.fitted(to: content, policy: fit) } : nil
            return refitted.map(settled.flying(to:)) ?? underway
        } ?? self
    }

    public func fitted(to content: CGRect, in bounds: CGRect? = nil, policy: CanvasFit = CanvasFit()) -> Self? {
        let bounds = bounds ?? self.bounds
        let rotationTransform = CGAffineTransform(rotationAngle: rotation.radians)
        let rotated = CGRect(origin: .zero, size: content.size).applying(rotationTransform).size
        let inset = policy.margin.isFinite ? max(0, policy.margin) : 0
        let available = CGSize(width: bounds.width - 2 * inset, height: bounds.height - 2 * inset)
        let requestedScale = min(max(0, available.width) / rotated.width, max(0, available.height) / rotated.height, policy.maximumScale)
        let fitted = min(max(requestedScale, scaleRange.lowerBound), scaleRange.upperBound)
        return !bounds.isFiniteNonEmpty || !content.isFiniteNonEmpty || policy.maximumScale.isNaN || policy.maximumScale <= 0
            ? nil
            : placing(CGPoint(x: content.midX, y: content.midY), at: CGPoint(x: bounds.midX, y: bounds.midY), scale: fitted, rotation: rotation, followsFit: policy.followsContent)?.replacing(
                viewportSize: bounds.size)
    }

    public func centering(on worldPoint: CGPoint, at anchor: CGPoint? = nil, scale requestedScale: CGFloat? = nil) -> Self {
        let targetScale = requestedScale.map { min(max($0, scaleRange.lowerBound), scaleRange.upperBound) } ?? scale
        let viewportAnchor = anchor.flatMap { $0.isFinite ? $0 : nil } ?? center
        return worldPoint.isFinite && targetScale.isFinite && targetScale > 0 ? (placing(worldPoint, at: viewportAnchor, scale: targetScale, rotation: rotation, followsFit: false) ?? self) : self
    }

    public func snapped(to worldSpacing: CGFloat, anchor: CGPoint? = nil) -> Self {
        let validSpacing = worldSpacing.isFinite && worldSpacing > 0 ? worldSpacing : nil
        return validSpacing.flatMap { spacing in
            let viewportAnchor = anchor.flatMap { $0.isFinite ? $0 : nil } ?? center
            let worldPoint = viewportAnchor.applying(viewportToWorld)
            let snappedWorld = CGPoint(x: (worldPoint.x / spacing).rounded() * spacing, y: (worldPoint.y / spacing).rounded() * spacing)
            return snappedWorld.isFinite ? placing(snappedWorld, at: viewportAnchor, scale: scale, rotation: rotation, followsFit: false) : nil
        } ?? self
    }

    func snapped(to worldSpacing: CGFloat, within region: CGRect?) -> Self {
        let aligned = snapped(to: worldSpacing).constrained(to: region)
        let settled =
            offsetLimits(for: region).flatMap { limits in
                let isFree = (x: limits.x.lowerBound < offset.x && offset.x < limits.x.upperBound, y: limits.y.lowerBound < offset.y && offset.y < limits.y.upperBound)
                return aligned.replacing(offset: CGPoint(x: isFree.x ? aligned.offset.x : offset.x, y: isFree.y ? aligned.offset.y : offset.y))
            } ?? aligned
        return settled.keepingFit(of: self)
    }

    func advanced(toward target: Self, covering worldSpacing: CGFloat) -> Self {
        let delta = CGSize(width: target.offset.x - offset.x, height: target.offset.y - offset.y)
        let world = delta.applying(viewportToWorld)
        let reach = max(abs(world.width), abs(world.height))
        let stretch = reach > 0 ? max(1, worldSpacing / reach) : 1
        return translated(by: CGSize(width: delta.width * stretch, height: delta.height * stretch))
    }

    func keepingFit(of origin: Self) -> Self { replacing(followsFit: origin.followsFit) == origin ? origin : self }

    public func transformed(anchoredAt anchor: CGPoint, by multiplier: CGFloat = 1, rotation delta: Angle = .zero) -> Self {
        multiplier > 0 ? transformed(to: scale * multiplier, anchoredAt: anchor, rotation: rotation + delta) : self
    }

    public func transformed(to requestedScale: CGFloat, anchoredAt anchor: CGPoint, rotation requestedRotation: Angle? = nil) -> Self {
        let requestedRotation = requestedRotation ?? rotation
        let targetScale = min(max(requestedScale, scaleRange.lowerBound), scaleRange.upperBound)
        let targetRotation = Self.normalizedAngle(requestedRotation)
        return requestedScale.isNaN || !requestedRotation.radians.isFinite || (targetScale == scale && targetRotation == rotation)
            ? self : placing(anchor.applying(viewportToWorld), at: anchor, scale: targetScale, rotation: targetRotation, followsFit: false) ?? self
    }

    public func translated(by translation: CGSize, followsFit: Bool = false) -> Self {
        let next = CGPoint(x: offset.x + translation.width, y: offset.y + translation.height)
        return next == offset ? self : replacing(offset: next, followsFit: followsFit) ?? self
    }

    func placing(_ world: CGPoint, at anchor: CGPoint, scale: CGFloat, rotation: Angle, followsFit: Bool) -> Self? {
        let projected = world.applying(CGAffineTransform(rotationAngle: rotation.radians).scaledBy(x: scale, y: scale))
        return replacing(offset: CGPoint(x: anchor.x - projected.x, y: anchor.y - projected.y), scale: scale, rotation: rotation, followsFit: followsFit)
    }

    // --- [CONSTRAINTS]

    public func constrained(to contentBounds: CGRect?, in bounds: CGRect? = nil, rubberBand: RubberBand? = nil) -> Self {
        let bounds = bounds ?? self.bounds
        let clamped = offsetLimits(for: contentBounds, in: bounds)?.clamped(offset)
        return clamped.map { boundary in
            let position = CGPoint(
                x: boundary.x + (rubberBand?.offset(for: offset.x - boundary.x, dimension: bounds.width) ?? 0),
                y: boundary.y + (rubberBand?.offset(for: offset.y - boundary.y, dimension: bounds.height) ?? 0))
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

    func offsetLimits(for contentBounds: CGRect?, in bounds: CGRect? = nil) -> OffsetLimits? {
        let bounds = bounds ?? self.bounds
        switch contentBounds {
        case let content? where content.isFiniteNonEmpty && bounds.isFiniteNonEmpty:
            let projected = content.applying(CGAffineTransform(rotationAngle: rotation.radians).scaledBy(x: scale, y: scale))
            switch (
                Self.offsetRange(contentStart: projected.minX - bounds.minX, contentLength: projected.width, viewportLength: bounds.width),
                Self.offsetRange(contentStart: projected.minY - bounds.minY, contentLength: projected.height, viewportLength: bounds.height)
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

    func displacement(at elapsed: TimeInterval) -> CGSize {
        let time = elapsed.isNaN ? 0 : min(duration, max(0, elapsed))
        return CGSize(width: curve.displacement(initialVelocity.dx, at: time), height: curve.displacement(initialVelocity.dy, at: time))
    }

    func arrival(at displacement: CGFloat, along axis: Axis) -> (time: TimeInterval, velocity: CGFloat)? {
        let velocity = axis == .horizontal ? initialVelocity.dx : initialVelocity.dy
        let total = curve.displacement(velocity, at: .infinity)
        let fraction = displacement / total
        switch fraction {
        case 0..<1:
            let time = -log1p(-fraction) * (total / velocity)
            return time < duration ? (time, curve.velocity(velocity, at: time)) : nil
        default: return nil
        }
    }
}

struct CanvasGlide: Equatable, Sendable {
    private static let settledShare = 1e-4

    let start: CanvasViewport
    let target: CanvasViewport
    let duration: TimeInterval
    private let spring: Spring
    private let launch: Double
    private let zoom: Double
    private let turn: Double
    private let pivot: CGPoint?

    init?(from start: CanvasViewport, to target: CanvasViewport, zoomVelocity: Double = 0, spring: Spring = .snappy) {
        let zoom = Double(log(target.scale / start.scale))
        let turn = (target.rotation.radians - start.rotation.radians).remainder(dividingBy: 2 * .pi)
        let launch = abs(zoom) > 1e-6 && zoomVelocity.isFinite ? zoomVelocity / zoom : 0
        let duration = spring.settlingDuration(target: 1, initialVelocity: launch, epsilon: Self.settledShare)
        switch duration {
        case 0... where start != target && duration.isFinite && duration > 0:
            self.start = start
            self.target = target
            self.duration = duration
            self.spring = spring
            self.launch = launch
            self.zoom = zoom
            self.turn = turn
            pivot = Self.pivot(from: start.offset, to: target.offset, by: Self.motion(scale: target.scale / start.scale, turn: turn))
        default: return nil
        }
    }

    private static func motion(scale: CGFloat, turn: Double) -> CGAffineTransform { CGAffineTransform(rotationAngle: turn).scaledBy(x: scale, y: scale) }

    private static func pivot(from start: CGPoint, to end: CGPoint, by motion: CGAffineTransform) -> CGPoint? {
        let moved = start.applying(motion)
        let (across, along) = (1 - motion.a, -motion.b)
        let determinant = across * across + along * along
        let travel = CGVector(dx: end.x - moved.x, dy: end.y - moved.y)
        return determinant > 1e-12 ? CGPoint(x: (travel.dx * across + travel.dy * along) / determinant, y: (travel.dy * across - travel.dx * along) / determinant) : nil
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        switch elapsed {
        case ..<duration:
            let share = spring.value(target: 1, initialVelocity: launch, time: max(0, elapsed))
            let growth = CGFloat(exp(zoom * share))
            let scale = min(max(start.scale * growth, start.scaleRange.lowerBound), start.scaleRange.upperBound)
            let anchor = pivot ?? start.offset
            let turned = CGPoint(x: start.offset.x - anchor.x, y: start.offset.y - anchor.y).applying(Self.motion(scale: scale / start.scale, turn: turn * share))
            let travelled = pivot == nil ? CGFloat(share) : 0
            let drift = CGVector(dx: (target.offset.x - start.offset.x) * travelled, dy: (target.offset.y - start.offset.y) * travelled)
            let offset = CGPoint(x: anchor.x + turned.x + drift.dx, y: anchor.y + turned.y + drift.dy)
            return start.replacing(offset: offset, scale: scale, rotation: start.rotation + .radians(turn * share), followsFit: false) ?? target
        default: return target
        }
    }

    func zoomVelocity(at elapsed: TimeInterval) -> Double { elapsed < duration ? zoom * spring.velocity(target: 1, initialVelocity: launch, time: max(0, elapsed)) : 0 }
}

public struct CanvasRegion: Equatable, Sendable {
    public let scale: CGFloat
    public let rotation: Angle
    public let backingScale: CGFloat
    public let world: CGRect

    init(_ viewport: CanvasViewport) {
        scale = viewport.scale
        rotation = viewport.rotation
        backingScale = viewport.backingScale
        let turned = CGAffineTransform(scaleX: 1 / viewport.scale, y: 1 / viewport.scale).rotated(by: -viewport.rotation.radians)
        let extent = viewport.bounds.applying(turned).size
        let step = CGSize(width: extent.width / 2, height: extent.height / 2)
        let visible = viewport.visibleWorldBounds()
        let origin = CGPoint(x: floor(visible.minX / step.width) * step.width, y: floor(visible.minY / step.height) * step.height)
        world = !visible.isNull && origin.isFinite ? CGRect(origin: origin, size: CGSize(width: step.width * 3, height: step.height * 3)) : .null
    }

    public var effectiveBackingScale: CGFloat { scale * backingScale }

    public func world(margin: CGFloat) -> CGRect { margin.isFinite ? world.insetBy(dx: -margin / scale, dy: -margin / scale) : world }

    public func entries<ID: Hashable & Sendable>(in index: SpatialIndex<ID>, margin: CGFloat = 0) -> [SpatialIndex<ID>.Entry] { world.isNull ? [] : index.entries(intersecting: world(margin: margin)) }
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
            return viewport.transformed(to: scale, anchoredAt: anchor)
        case (.pan, false), (.zoom, _): return viewport
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EventModifiers { var chord: Self { intersection([.shift, .control, .option, .command]) } }

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace { public static var canvasViewport: Self { .named(CanvasCoordinateSpace.viewport) } }
