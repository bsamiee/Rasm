public import CoreGraphics
internal import MemberwiseInit
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorSegment: Equatable, Sendable {
    case line(SIMD2<Float>, SIMD2<Float>)
    case quadratic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
    case cubic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
}

extension VectorSegment {
    var controls: [SIMD2<Float>] {
        switch self {
        case .line(let start, let end): [start, start + (end - start) / 3, end + (start - end) / 3, end]
        case .quadratic(let start, let control, let end): [start, start + (control - start) * (2 / 3), end + (control - end) * (2 / 3), end]
        case .cubic(let start, let first, let second, let end): [start, first, second, end]
        }
    }

    public static func contours(of path: CGPath, transform: CGAffineTransform = .identity, closingOpenSubpaths: Bool = false) -> [[Self]] {
        var contours: [[Self]] = []
        var segments: [Self] = []
        var start = SIMD2<Float>.zero
        var cursor = start
        func emit(closed: Bool) {
            switch segments.isEmpty {
            case true: ()
            case false:
                let close = (closed || closingOpenSubpaths) && cursor != start
                contours.append(close ? segments + [.line(cursor, start)] : segments)
                segments = []
            }
        }
        func append(_ segment: Self, to end: SIMD2<Float>) {
            segments.append(segment)
            cursor = end
        }
        unsafe path.applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            func point(_ index: Int) -> SIMD2<Float> {
                let point = unsafe element.points[index].applying(transform)
                return SIMD2(Float(point.x), Float(point.y))
            }
            switch unsafe element.type {
            case .moveToPoint:
                emit(closed: false)
                cursor = point(0)
                start = cursor
            case .addLineToPoint:
                let end = point(0)
                append(.line(cursor, end), to: end)
            case .addQuadCurveToPoint:
                let end = point(1)
                append(.quadratic(cursor, point(0), end), to: end)
            case .addCurveToPoint:
                let end = point(2)
                append(.cubic(cursor, point(0), point(1), end), to: end)
            case .closeSubpath:
                emit(closed: true)
                cursor = start
            @unknown default: ()
            }
        }
        emit(closed: false)
        return contours
    }

    fileprivate static func filled(_ path: CGPath, rule: VectorFillRule, transform: CGAffineTransform) -> [Self] {
        func placed() -> CGPath {
            let placed = CGMutablePath()
            placed.addPath(path, transform: transform)
            return placed
        }
        let local = transform.isIdentity ? path : placed()
        return contours(of: local.normalized(using: rule == .evenOdd ? .evenOdd : .winding), closingOpenSubpaths: true).flatMap(\.self)
    }
}

public struct VectorClip: Equatable, Sendable {
    public let segments: [VectorSegment]
    public let fillRule: VectorFillRule
    public let opacity: Float

    public init(segments: [VectorSegment], fillRule: VectorFillRule = .nonZero, opacity: Float = 1) {
        self.segments = segments
        self.fillRule = fillRule
        self.opacity = opacity.isFinite ? min(max(opacity, 0), 1) : 0
    }
}

extension VectorClip {
    public init(_ path: CGPath, fillRule: VectorFillRule = .nonZero, opacity: Float = 1, transform: CGAffineTransform = .identity) {
        self.init(segments: VectorSegment.filled(path, rule: fillRule, transform: transform), fillRule: fillRule, opacity: opacity)
    }
}

@MemberwiseInit(.public) public struct VectorStrokeStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Width: Equatable, Sendable {
        public var position: Float
        public var left: Float
        public var right: Float
    }

    public static let standard = Self()

    public var startCap: VectorCap = .round
    public var endCap: VectorCap = .round
    public var join: VectorJoin = .round
    public var miterLimit: Float = 1
    public var dashes: [Float] = []
    public var dashPhase: Float = 0
    public var offset: Float = 0
    public var startTaper: Float = 0
    public var endTaper: Float = 0
    public var bristleWidth: Float = 0
    public var bristleLength: Float = 0
    public var widths: [Width] = []
    public var space: VectorWidthSpace = .path
}

public struct VectorPath: Equatable, Sendable {
    public let segments: [VectorSegment]
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
    public let strokeWidth: Float
    public let strokeWidthUnit: VectorLengthUnit
    public let strokeStyle: VectorStrokeStyle
    public let fillRule: VectorFillRule
    public let blendMode: ShaderBlendMode
    public let clips: [VectorClip]

    public init(
        segments: [VectorSegment], fillColor: SIMD4<Float>, strokeColor: SIMD4<Float> = .zero, strokeWidth: Float = 0, strokeWidthUnit: VectorLengthUnit = .pixels, strokeStyle: VectorStrokeStyle = .standard,
        fillRule: VectorFillRule = .nonZero, blendMode: ShaderBlendMode = .normal, clips: [VectorClip] = []
    ) {
        self.segments = segments
        self.fillColor = fillColor
        self.strokeColor = strokeColor
        self.strokeWidth = strokeWidth
        self.strokeWidthUnit = strokeWidthUnit
        self.strokeStyle = strokeStyle
        self.fillRule = fillRule
        self.blendMode = blendMode
        self.clips = clips
    }
}

extension VectorPath {
    public init(_ path: CGPath, fillColor: SIMD4<Float>, fillRule: VectorFillRule = .nonZero, blendMode: ShaderBlendMode = .normal, clips: [VectorClip] = [], transform: CGAffineTransform = .identity)
    { self.init(segments: VectorSegment.filled(path, rule: fillRule, transform: transform), fillColor: fillColor, fillRule: fillRule, blendMode: blendMode, clips: clips) }

    public init(
        stroking path: CGPath, color: SIMD4<Float>, width: CGFloat, cap: CGLineCap = .butt, join: CGLineJoin = .miter, miterLimit: CGFloat = 10, dash: [CGFloat] = [], phase: CGFloat = 0,
        blendMode: ShaderBlendMode = .normal, clips: [VectorClip] = [], transform: CGAffineTransform = .identity
    ) {
        func outline() -> CGPath {
            let centerline = dash.isEmpty ? path : path.copy(dashingWithPhase: phase, lengths: dash)
            return centerline.copy(strokingWithWidth: width, lineCap: cap, lineJoin: join, miterLimit: miterLimit)
        }
        let segments = width.isFinite && width > 0 ? VectorSegment.filled(outline(), rule: .nonZero, transform: transform) : []
        self.init(segments: segments, fillColor: color, blendMode: blendMode, clips: clips)
    }
}
