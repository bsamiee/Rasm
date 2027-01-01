public import CoreGraphics
public import Desktop
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CanvasFit: Equatable, Sendable {
    public var margin: CGFloat = 0
    public var maximumScale: CGFloat = 1
    public var followsContent: Bool = true
}

public enum CanvasLimits: Equatable, Sendable {
    case content
    case bounds(CGRect)
    case unlimited
}

@MemberwiseInit(.public) public struct CanvasExtent: Equatable, Sendable {
    public var content: CGRect? = nil
    public var limits: CanvasLimits = .content
    public var fit: CanvasFit = CanvasFit()
    public var rubberBand: RubberBand? = nil

    var region: CGRect? {
        switch limits {
        case .content: content
        case .bounds(let region): region
        case .unlimited: nil
        }
    }
}

public struct CanvasViewport: Equatable, Sendable {
    public struct Placement: Equatable, Sendable {
        public fileprivate(set) var offset = CGPoint.zero
        public fileprivate(set) var scale: CGFloat = 1
        public fileprivate(set) var rotation = Angle.zero
        public fileprivate(set) var followsFit = false
    }

    struct OffsetLimits {
        let x: ClosedRange<CGFloat>
        let y: ClosedRange<CGFloat>

        func clamped(_ offset: CGPoint) -> CGPoint { CGPoint(x: offset.x[within: x], y: offset.y[within: y]) }
    }

    public static let defaultScaleRange: ClosedRange<CGFloat> = 0.001...32

    public private(set) var placement = Placement()
    public private(set) var heading: Placement?
    public private(set) var viewportSize = CGSize.zero
    public private(set) var backingScale: CGFloat = 1
    public private(set) var scaleRange = Self.defaultScaleRange

    public init() {}

    public init?(
        offset: CGPoint = .zero, scale: CGFloat = 1, rotation: Angle = .zero, backingScale: CGFloat = 1, followsFit: Bool = false, viewportSize: CGSize = .zero,
        scaleRange: ClosedRange<CGFloat> = Self.defaultScaleRange
    ) {
        let target = scale[within: scaleRange]
        let usableScale = scale.isFinite && scaleRange.lowerBound > 0 && (1 / scaleRange.lowerBound).isFinite && scaleRange.upperBound.isFinite
        let usableDisplay = rotation.radians.isFinite && backingScale > 0 && (1 / backingScale).isFinite && (target * backingScale).isFinite
        switch viewportSize {
        case let size where size.isFinite && size.width >= 0 && size.height >= 0 && usableScale && usableDisplay && (offset.x / target).isFinite && (offset.y / target).isFinite:
            placement = Placement(offset: offset, scale: target, rotation: Self.normalizedAngle(rotation), followsFit: followsFit)
            self.backingScale = backingScale
            self.viewportSize = viewportSize
            self.scaleRange = scaleRange
        default: return nil
        }
    }

    public var offset: CGPoint { placement.offset }
    public var scale: CGFloat { placement.scale }
    public var rotation: Angle { placement.rotation }
    public var followsFit: Bool { placement.followsFit }

    public var bounds: CGRect { CGRect(origin: .zero, size: viewportSize) }
    var center: CGPoint { CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2) }

    public var effectiveBackingScale: CGFloat { scale * backingScale }
    public var pixelAlignedOffset: CGPoint { offset.pixelAligned(scale: backingScale) }
    public var region: CanvasRegion { CanvasRegion(self) }

    public var worldToViewport: CGAffineTransform { CGAffineTransform(translationX: offset.x, y: offset.y).rotated(by: rotation.radians).scaledBy(x: scale, y: scale) }
    public var viewportToWorld: CGAffineTransform { inverseLinearTransform.translatedBy(x: -offset.x, y: -offset.y) }
    fileprivate var inverseLinearTransform: CGAffineTransform { CGAffineTransform(scaleX: 1 / scale, y: 1 / scale).rotated(by: -rotation.radians) }

    var destination: Self? { viewportSize.isPositiveFinite ? requested : nil }
    var requested: Self? { heading.flatMap { heading in replacing(offset: heading.offset, scale: heading.scale, rotation: heading.rotation, followsFit: heading.followsFit) } }

    // --- [VISIBILITY]

    public func visibleWorldBounds(in bounds: CGRect? = nil, margin: CGFloat = 0) -> CGRect {
        let viewportRect = bounds ?? self.bounds
        let padding = margin.isFinite ? max(0, margin) : 0
        let projected = viewportRect.insetBy(dx: -padding, dy: -padding).applying(viewportToWorld)
        return viewportRect.isFiniteNonEmpty && projected.origin.isFinite && projected.size.isFinite && projected.maxX.isFinite && projected.maxY.isFinite ? projected.standardized : .null
    }

    public func isVisible(_ content: CGRect, in bounds: CGRect? = nil, margin: CGFloat = 0) -> Bool {
        let padding = margin.isFinite ? max(0, margin) : 0
        let screen = (bounds ?? self.bounds).insetBy(dx: -padding, dy: -padding)
        return screen.intersects(content.applying(worldToViewport)) && content.intersects(visibleWorldBounds(in: bounds, margin: padding))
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

    public var settled: Self {
        var next = self
        next.heading = nil
        return next
    }

    public func flying(to target: Self) -> Self {
        var next = self
        next.heading = target.placement
        return next.destination == settled ? settled : next
    }

    public func resized(to newSize: CGSize, backingScale newBackingScale: CGFloat, within extent: CanvasExtent = CanvasExtent()) -> Self {
        let isPlaced = viewportSize.isPositiveFinite && newSize.isPositiveFinite
        let shift = isPlaced ? CGSize(width: (newSize.width - viewportSize.width) / 2, height: (newSize.height - viewportSize.height) / 2) : .zero
        func placed(_ position: Self) -> Self? {
            position.replacing(backingScale: newBackingScale, viewportSize: newSize).map { resized in
                let refitted = position.followsFit ? extent.content.flatMap { resized.fitted(to: $0, policy: extent.fit) } : nil
                return (refitted ?? resized.translated(by: shift, followsFit: position.followsFit)).constrained(to: extent.region)
            }
        }
        return placed(settled).map { position in requested.flatMap(placed).map(position.flying(to:)) ?? position } ?? self
    }

    public func fitted(to content: CGRect, in bounds: CGRect? = nil, policy: CanvasFit = CanvasFit()) -> Self? {
        let bounds = bounds ?? self.bounds
        let rotationTransform = CGAffineTransform(rotationAngle: rotation.radians)
        let rotated = CGRect(origin: .zero, size: content.size).applying(rotationTransform).size
        let inset = policy.margin.isFinite ? max(0, policy.margin) : 0
        let available = CGSize(width: bounds.width - 2 * inset, height: bounds.height - 2 * inset)
        let requestedScale = min(max(0, available.width) / rotated.width, max(0, available.height) / rotated.height, policy.maximumScale)
        let fitted = requestedScale[within: scaleRange]
        return !bounds.isFiniteNonEmpty || !content.isFiniteNonEmpty || policy.maximumScale.isNaN || policy.maximumScale <= 0
            ? nil
            : placing(CGPoint(x: content.midX, y: content.midY), at: CGPoint(x: bounds.midX, y: bounds.midY), scale: fitted, rotation: rotation, followsFit: policy.followsContent)?.replacing(
                viewportSize: bounds.size)
    }

    public func centering(on worldPoint: CGPoint, at anchor: CGPoint? = nil, scale requestedScale: CGFloat? = nil) -> Self {
        let targetScale = requestedScale?[within: scaleRange] ?? scale
        let viewportAnchor = anchor.flatMap { $0.isFinite ? $0 : nil } ?? center
        return worldPoint.isFinite && targetScale.isFinite && targetScale > 0 ? (placing(worldPoint, at: viewportAnchor, scale: targetScale, rotation: rotation, followsFit: false) ?? self) : self
    }

    func magnifying(at anchor: CGPoint, onto subject: CGRect?, within extent: CanvasExtent, style: CanvasStyle) -> Self {
        let fit = extent.fit
        let whole = extent.content.flatMap { fitted(to: $0, policy: fit) }
        let base = whole?.scale ?? CGFloat(1)[within: scaleRange]
        let closer = base * max(1, style.smartZoomFactor)
        let isClose = scale > base * max(1, style.smartZoomTolerance)
        let framed = isClose ? whole : subject.flatMap { fitted(to: $0, policy: CanvasFit(margin: fit.margin, maximumScale: max(fit.maximumScale, closer), followsContent: false)) }
        return (framed ?? transformed(to: isClose ? base : closer, anchoredAt: anchor)).constrained(to: extent.region)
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

    func keepingFit(of origin: Self) -> Self { replacing(followsFit: origin.followsFit) == origin ? origin : self }

    public func transformed(anchoredAt anchor: CGPoint, by multiplier: CGFloat = 1, rotation delta: Angle = .zero) -> Self {
        multiplier > 0 ? transformed(to: scale * multiplier, anchoredAt: anchor, rotation: rotation + delta) : self
    }

    public func transformed(to requestedScale: CGFloat, anchoredAt anchor: CGPoint, rotation requestedRotation: Angle? = nil) -> Self {
        let requestedRotation = requestedRotation ?? rotation
        let targetScale = requestedScale[within: scaleRange]
        let targetRotation = Self.normalizedAngle(requestedRotation)
        return requestedScale.isNaN || !requestedRotation.radians.isFinite || (targetScale == scale && targetRotation == rotation)
            ? self : placing(anchor.applying(viewportToWorld), at: anchor, scale: targetScale, rotation: targetRotation, followsFit: false) ?? self
    }

    public func translated(by translation: CGSize, followsFit: Bool = false) -> Self {
        let next = CGPoint(x: offset.x + translation.width, y: offset.y + translation.height)
        return next == offset ? self : replacing(offset: next, followsFit: followsFit) ?? self
    }

    func advanced(toward target: Self, covering worldSpacing: CGFloat) -> Self {
        let delta = CGSize(width: target.offset.x - offset.x, height: target.offset.y - offset.y)
        let world = delta.applying(viewportToWorld)
        let reach = max(abs(world.width), abs(world.height))
        let stretch = reach > 0 ? max(1, worldSpacing / reach) : 1
        return translated(by: CGSize(width: delta.width * stretch, height: delta.height * stretch))
    }

    func placing(_ world: CGPoint, at anchor: CGPoint, scale: CGFloat, rotation: Angle, followsFit: Bool) -> Self? {
        let projected = world.applying(CGAffineTransform(rotationAngle: rotation.radians).scaledBy(x: scale, y: scale))
        return replacing(offset: CGPoint(x: anchor.x - projected.x, y: anchor.y - projected.y), scale: scale, rotation: rotation, followsFit: followsFit)
    }

    func replacing(
        offset: CGPoint? = nil, scale: CGFloat? = nil, rotation: Angle? = nil, backingScale: CGFloat? = nil, followsFit: Bool? = nil, viewportSize: CGSize? = nil,
        scaleRange: ClosedRange<CGFloat>? = nil
    ) -> Self? {
        Self(
            offset: offset ?? self.offset, scale: scale ?? self.scale, rotation: rotation ?? self.rotation, backingScale: backingScale ?? self.backingScale, followsFit: followsFit ?? self.followsFit,
            viewportSize: viewportSize ?? self.viewportSize, scaleRange: scaleRange ?? self.scaleRange)
    }

    private static func normalizedAngle(_ angle: Angle) -> Angle {
        let radians = angle.radians.remainder(dividingBy: 2 * .pi)
        return .radians(radians == -.pi ? .pi : radians)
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

public struct CanvasRegion: Equatable, Sendable {
    public let scale: CGFloat
    public let rotation: Angle
    public let backingScale: CGFloat
    public let world: CGRect

    public init(_ viewport: CanvasViewport, overscan: CGFloat = CanvasStyle.standard.overscan) {
        scale = viewport.scale
        rotation = viewport.rotation
        backingScale = viewport.backingScale
        let extent = viewport.bounds.applying(viewport.inverseLinearTransform).size
        let step = CGSize(width: extent.width * overscan, height: extent.height * overscan)
        let visible = viewport.visibleWorldBounds()
        let origin = CGPoint(x: floor(visible.minX / step.width) * step.width, y: floor(visible.minY / step.height) * step.height)
        let coverage = CGRect(origin: origin, size: CGSize(width: extent.width + step.width, height: extent.height + step.height))
        world = overscan > 0 && coverage.isFiniteNonEmpty && coverage.contains(visible) ? coverage : visible
    }

    public var effectiveBackingScale: CGFloat { scale * backingScale }

    public func world(margin: CGFloat) -> CGRect { margin.isFinite ? world.insetBy(dx: -margin / scale, dy: -margin / scale) : world }
    public func entries<ID: Hashable & Sendable>(in index: SpatialIndex<ID>, margin: CGFloat = 0) -> [SpatialIndex<ID>.Entry] { world.isNull ? [] : index.entries(intersecting: world(margin: margin)) }
}

private enum CanvasCoordinateSpace: Hashable { case viewport }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace { public static var canvasViewport: Self { .named(CanvasCoordinateSpace.viewport) } }

extension EnvironmentValues { @Entry var canvasExtent = CanvasExtent() }
