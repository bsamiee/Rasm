public import CoreGraphics
internal import Desktop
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

    public var worldToViewport: CGAffineTransform { Self.transform(scale: scale, turn: rotation.radians, offset: offset) }
    public var viewportToWorld: CGAffineTransform { inverseLinearTransform.translatedBy(x: -offset.x, y: -offset.y) }
    var inverseLinearTransform: CGAffineTransform { Self.transform(scale: 1 / scale, turn: -rotation.radians) }

    private static func transform(scale: CGFloat, turn: Double, offset: CGPoint = .zero) -> CGAffineTransform {
        let scaled = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: offset.x, ty: offset.y)
        return turn == 0 ? scaled : scaled.rotated(by: turn)
    }

    var destination: Self? { viewportSize.isPositiveFinite ? requested : nil }
    var requested: Self? { heading.flatMap { heading in replacing(offset: heading.offset, scale: heading.scale, rotation: heading.rotation, followsFit: heading.followsFit) } }

    // --- [VISIBILITY]

    public func visibleWorldBounds(in bounds: CGRect? = nil, margin: CGFloat = 0) -> CGRect {
        let viewportRect = bounds ?? self.bounds
        let padding = margin.isFinite ? max(0, margin) : 0
        let padded = viewportRect.insetBy(dx: -padding, dy: -padding)
        let inverse = inverseLinearTransform
        let origin = CGPoint(x: padded.minX - offset.x, y: padded.minY - offset.y).applying(inverse)
        let projected = CGRect(origin: .zero, size: padded.size).applying(inverse).offsetBy(dx: origin.x, dy: origin.y)
        return viewportRect.isFiniteNonEmpty && projected.isFiniteNonEmpty ? projected : .null
    }

    public func isVisible(_ content: CGRect, in bounds: CGRect? = nil, margin: CGFloat = 0) -> Bool {
        let padding = margin.isFinite ? max(0, margin) : 0
        let screen = (bounds ?? self.bounds).insetBy(dx: -padding, dy: -padding)
        return screen.intersects(content.applying(worldToViewport)) && content.intersects(visibleWorldBounds(in: bounds, margin: padding))
    }

    // --- [PIXELS]

    public var worldToDrawable: CGAffineTransform { Self.transform(scale: effectiveBackingScale, turn: rotation.radians, offset: CGPoint(x: offset.x * backingScale, y: offset.y * backingScale)) }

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
        let rotated = rotation == .zero ? content.size : CGRect(origin: .zero, size: content.size).applying(CGAffineTransform(rotationAngle: rotation.radians)).size
        let inset = policy.margin.isFinite ? max(0, policy.margin) : 0
        let available = CGSize(width: bounds.width - 2 * inset, height: bounds.height - 2 * inset)
        let requestedScale = min(max(0, available.width) / rotated.width, max(0, available.height) / rotated.height, policy.maximumScale)
        let fitted = requestedScale[within: scaleRange]
        return !bounds.isFiniteNonEmpty || !content.isFiniteNonEmpty || policy.maximumScale.isNaN || policy.maximumScale <= 0
            ? nil : placing(CGPoint(x: content.midX, y: content.midY), at: CGPoint(x: bounds.midX, y: bounds.midY), scale: fitted, followsFit: policy.followsContent, viewportSize: bounds.size)
    }

    public func centering(on worldPoint: CGPoint, at anchor: CGPoint? = nil, scale requestedScale: CGFloat? = nil) -> Self {
        let targetScale = requestedScale?[within: scaleRange] ?? scale
        let viewportAnchor = anchor.flatMap { $0.isFinite ? $0 : nil } ?? center
        return worldPoint.isFinite && targetScale.isFinite && targetScale > 0 ? (placing(worldPoint, at: viewportAnchor, scale: targetScale, followsFit: false) ?? self) : self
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
        let pitch = worldSpacing * scale
        func remainder(_ value: CGFloat) -> CGFloat {
            let residual = value.truncatingRemainder(dividingBy: pitch)
            let next = pitch - abs(residual)
            return abs(residual) < next ? residual : residual < 0 ? next : -next
        }
        switch pitch {
        case _ where !worldSpacing.isFinite || pitch <= 0: return self
        default:
            let pivot = anchor.flatMap { $0.isFinite ? $0 : nil } ?? center
            let axes = CGAffineTransform(rotationAngle: rotation.radians)
            let radius = CGSize(width: pivot.x - offset.x, height: pivot.y - offset.y).applying(axes.inverted())
            return translated(by: CGSize(width: remainder(radius.width), height: remainder(radius.height)).applying(axes))
        }
    }

    func snapped(to worldSpacing: CGFloat, within region: CGRect?) -> Self {
        let aligned = snapped(to: worldSpacing)
        func snap(_ start: Double, to value: Double, within range: ClosedRange<Double>) -> Double { range.lowerBound < start && start < range.upperBound ? value[within: range] : start }
        let point = offsetLimits(for: region).map { limits in CGPoint(x: snap(offset.x, to: aligned.offset.x, within: limits.x), y: snap(offset.y, to: aligned.offset.y, within: limits.y)) }
        return (point.flatMap { $0 == aligned.offset ? nil : aligned.replacing(offset: $0) } ?? aligned).keepingFit(of: self)
    }

    func keepingFit(of origin: Self) -> Self { followsFit != origin.followsFit && replacing(followsFit: origin.followsFit) == origin ? origin : self }

    public func transformed(anchoredAt anchor: CGPoint, by multiplier: CGFloat = 1, rotation delta: Angle = .zero) -> Self {
        multiplier > 0 ? transformed(to: scale * multiplier, anchoredAt: anchor, rotation: rotation + delta) : self
    }

    public func transformed(to requestedScale: CGFloat, anchoredAt anchor: CGPoint, rotation requestedRotation: Angle? = nil) -> Self {
        let requestedRotation = requestedRotation ?? rotation
        let targetScale = requestedScale[within: scaleRange]
        let targetRotation = Self.normalizedAngle(requestedRotation)
        let changes = !requestedScale.isNaN && requestedRotation.radians.isFinite && (targetScale != scale || targetRotation != rotation)
        return changes
            ? replacing(
                offset: transformedOffset(anchoredAt: anchor, scale: targetScale, turn: targetRotation.radians - rotation.radians), scale: targetScale, rotation: targetRotation, followsFit: false)
                ?? self : self
    }

    func transformedOffset(anchoredAt anchor: CGPoint, scale target: CGFloat, turn: Double) -> CGPoint {
        let ratio = target / scale
        let radius = CGPoint(x: offset.x - anchor.x, y: offset.y - anchor.y)
        let moved = ratio.isNormal ? radius.applying(Self.transform(scale: ratio, turn: turn)) : CGPoint(x: radius.x / scale, y: radius.y / scale).applying(Self.transform(scale: target, turn: turn))
        return CGPoint(x: anchor.x + moved.x, y: anchor.y + moved.y)
    }

    public func translated(by translation: CGSize, followsFit: Bool = false) -> Self {
        let point = CGPoint(x: offset.x + translation.width, y: offset.y + translation.height)
        return point == offset ? self : replacing(offset: point, followsFit: followsFit) ?? self
    }

    func advanced(toward target: Self, covering worldSpacing: CGFloat) -> Self {
        let delta = CGSize(width: target.offset.x - offset.x, height: target.offset.y - offset.y)
        let aligned = delta.applying(CGAffineTransform(rotationAngle: -rotation.radians))
        let reach = max(abs(aligned.width), abs(aligned.height))
        let pitch = worldSpacing * scale
        return reach > 0 && reach < pitch ? translated(by: CGSize(width: delta.width / reach * pitch, height: delta.height / reach * pitch)) : target
    }

    private func placing(_ world: CGPoint, at anchor: CGPoint, scale: CGFloat, followsFit: Bool, viewportSize: CGSize? = nil) -> Self? {
        let projected = world.applying(Self.transform(scale: scale, turn: rotation.radians))
        return replacing(offset: CGPoint(x: anchor.x - projected.x, y: anchor.y - projected.y), scale: scale, followsFit: followsFit, viewportSize: viewportSize)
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
        let point = adjustedOffset(for: contentBounds, in: bounds ?? self.bounds, by: rubberBand?.clampedOffset ?? { value, range, _ in value[within: range] })
        return point.flatMap { $0 == offset ? settled : replacing(offset: $0) } ?? self
    }

    func removingRubberBand(_ rubberBand: RubberBand?, within contentBounds: CGRect?) -> Self {
        let point = rubberBand.flatMap { adjustedOffset(for: contentBounds, in: bounds, by: $0.unclampedOffset) }
        return point.flatMap { $0 == offset ? nil : replacing(offset: $0, followsFit: false) } ?? self
    }

    private func adjustedOffset(for content: CGRect?, in bounds: CGRect, by adjust: (Double, ClosedRange<Double>, Double) -> Double) -> CGPoint? {
        offsetLimits(for: content, in: bounds).map { limits in CGPoint(x: adjust(offset.x, limits.x, bounds.width), y: adjust(offset.y, limits.y, bounds.height)) }
    }

    func offsetLimits(for contentBounds: CGRect?, in bounds: CGRect? = nil) -> (x: ClosedRange<Double>, y: ClosedRange<Double>)? {
        let bounds = bounds ?? self.bounds
        func range(from start: Double, gap: Double) -> ClosedRange<Double>? {
            let upper = max(0, gap) / 2 - start
            let lower = gap < 0 ? gap - start : upper
            return lower.isFinite && upper.isFinite ? lower...upper : nil
        }
        return contentBounds.flatMap { content in
            let projected = content.applying(Self.transform(scale: scale, turn: rotation.radians))
            let x = range(from: projected.minX - bounds.minX, gap: bounds.width - projected.width)
            let y = range(from: projected.minY - bounds.minY, gap: bounds.height - projected.height)
            return content.isFiniteNonEmpty && bounds.isFiniteNonEmpty ? x.flatMap { x in y.map { (x, $0) } } : nil
        }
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
        let visible = viewport.visibleWorldBounds()
        let extent = visible.size
        let step = CGSize(width: extent.width * overscan, height: extent.height * overscan)
        let origin = CGPoint(x: floor(visible.minX / step.width) * step.width, y: floor(visible.minY / step.height) * step.height)
        let coverage = CGRect(origin: origin, size: CGSize(width: extent.width + step.width, height: extent.height + step.height))
        world = overscan > 0 && coverage.isFiniteNonEmpty && coverage.contains(visible) ? coverage : visible
    }

    public var effectiveBackingScale: CGFloat { scale * backingScale }

    public func world(margin: CGFloat) -> CGRect { margin.isFinite ? world.insetBy(dx: -margin / scale, dy: -margin / scale) : world }
    public func entries<ID: Hashable & Sendable>(in index: SpatialIndex<ID>, margin: CGFloat = 0) -> [SpatialIndex<ID>.Entry] { world.isNull ? [] : index.entries(intersecting: world(margin: margin)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace { public static var canvasViewport: Self { .named(\EnvironmentValues.canvasViewport) } }

extension EnvironmentValues { @Entry var canvasExtent = CanvasExtent() }
