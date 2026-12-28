internal import Algorithms
public import CoreGraphics
internal import MemberwiseInit
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorSegment: Hashable, Sendable {
    case line(SIMD2<Float>, SIMD2<Float>)
    case quadratic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
    case cubic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
}

extension VectorSegment {
    var endpoints: (start: SIMD2<Float>, end: SIMD2<Float>) {
        switch self {
        case .line(let start, let end), .quadratic(let start, _, let end), .cubic(let start, _, _, let end): (start, end)
        }
    }

    package var curve: vector_curve {
        switch self {
        case .line(let start, let end): .init(from: start, to: end)
        case .quadratic(let start, let control, let end): .init(from: start, control: control, to: end)
        case .cubic(let start, let first, let second, let end): .init(from: start, startControl: first, endControl: second, to: end)
        }
    }

    package var isFinite: Bool { controls.allSatisfy { point in point.x.isFinite && point.y.isFinite } }

    var controls: [SIMD2<Float>] { [curve.start, curve.start_control, curve.end_control, curve.end] }

    public static func contours(of path: CGPath, transform: CGAffineTransform = .identity, closingOpenSubpaths: Bool = false) -> [[Self]] {
        subpaths(of: path, transform: transform, closingOpenSubpaths: closingOpenSubpaths).map(\.closedSegments)
    }

    public static func subpaths(of path: CGPath, transform: CGAffineTransform = .identity, closingOpenSubpaths: Bool = false) -> [VectorSubpath] {
        var contours: [VectorSubpath] = []
        var segments: [Self] = []
        var start = SIMD2<Float>.zero
        var cursor = start
        func emit(closed: Bool) {
            switch segments.isEmpty {
            case true: ()
            case false:
                contours.append(VectorSubpath(segments: segments, closed: closed || closingOpenSubpaths))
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

    fileprivate static func filled(_ path: CGPath, rule: vector_fill_rule, transform: CGAffineTransform) -> [VectorSubpath] {
        func placed() -> CGPath {
            let placed = CGMutablePath()
            placed.addPath(path, transform: transform)
            return placed
        }
        let local = transform.isIdentity ? path : placed()
        return subpaths(of: local.normalized(using: rule == .even_odd ? .evenOdd : .winding), closingOpenSubpaths: true)
    }
}

@MemberwiseInit(.public) public struct VectorSubpath: Equatable, Sendable {
    public let segments: [VectorSegment]
    public let closed: Bool

    var closedSegments: [VectorSegment] {
        switch (closed, segments.first?.endpoints.start, segments.last?.endpoints.end) {
        case (true, let start?, let end?) where start != end: segments + [.line(end, start)]
        default: segments
        }
    }

    static func inferred(_ segments: [VectorSegment]) -> [Self] {
        segments.chunked { previous, next in previous.endpoints.end == next.endpoints.start }.map { chunk in
            Self(segments: Array(chunk), closed: chunk.first?.endpoints.start == chunk.last?.endpoints.end)
        }
    }
}

public struct VectorClip: Equatable, Sendable {
    public let subpaths: [VectorSubpath]
    public let fillRule: vector_fill_rule
    public let opacity: Float

    public var segments: [VectorSegment] { subpaths.flatMap(\.closedSegments) }

    public init(segments: [VectorSegment], fillRule: vector_fill_rule = .non_zero, opacity: Float = 1) { self.init(subpaths: VectorSubpath.inferred(segments), fillRule: fillRule, opacity: opacity) }

    public init(subpaths: [VectorSubpath], fillRule: vector_fill_rule = .non_zero, opacity: Float = 1) {
        self.subpaths = subpaths
        self.fillRule = fillRule
        self.opacity = opacity.isFinite ? min(max(opacity, 0), 1) : 0
    }
}

extension VectorClip {
    public init(_ path: CGPath, fillRule: vector_fill_rule = .non_zero, opacity: Float = 1, transform: CGAffineTransform = .identity) {
        self.init(subpaths: VectorSegment.filled(path, rule: fillRule, transform: transform), fillRule: fillRule, opacity: opacity)
    }
}

@MemberwiseInit(.public) public struct VectorStrokeStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Width: Equatable, Sendable {
        public var position: Float
        public var left: Float
        public var right: Float
    }

    public static let standard = Self()

    public var startCap: vector_cap = .round
    public var endCap: vector_cap = .round
    public var join: vector_join = .round
    public var miterLimit: Float = 1
    public var dashes: [Float] = []
    public var dashPhase: Float = 0
    public var offset: Float = 0
    public var startTaper: Float = 0
    public var endTaper: Float = 0
    public var bristleWidth: Float = 0
    public var bristleLength: Float = 0
    public var widths: [Width] = []
    public var space: vector_width_space = .path
}

public struct VectorPath: Equatable, Sendable {
    public let subpaths: [VectorSubpath]
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
    public let strokeWidth: Float
    public let strokeWidthUnit: vector_length_unit
    public let strokeStyle: VectorStrokeStyle
    public let fillRule: vector_fill_rule
    public let blendMode: Blending_mode_code
    public let clips: [VectorClip]

    public var segments: [VectorSegment] { subpaths.flatMap(\.closedSegments) }

    public init(
        segments: [VectorSegment], fillColor: SIMD4<Float>, strokeColor: SIMD4<Float> = .zero, strokeWidth: Float = 0, strokeWidthUnit: vector_length_unit = .pixels,
        strokeStyle: VectorStrokeStyle = .standard, fillRule: vector_fill_rule = .non_zero, blendMode: Blending_mode_code = .blending_mode_code_normal, clips: [VectorClip] = []
    ) {
        self.init(
            subpaths: VectorSubpath.inferred(segments), fillColor: fillColor, strokeColor: strokeColor, strokeWidth: strokeWidth, strokeWidthUnit: strokeWidthUnit, strokeStyle: strokeStyle,
            fillRule: fillRule, blendMode: blendMode, clips: clips)
    }

    public init(
        subpaths: [VectorSubpath], fillColor: SIMD4<Float>, strokeColor: SIMD4<Float> = .zero, strokeWidth: Float = 0, strokeWidthUnit: vector_length_unit = .pixels,
        strokeStyle: VectorStrokeStyle = .standard, fillRule: vector_fill_rule = .non_zero, blendMode: Blending_mode_code = .blending_mode_code_normal, clips: [VectorClip] = []
    ) {
        self.subpaths = subpaths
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
    public init(
        _ path: CGPath, fillColor: SIMD4<Float>, fillRule: vector_fill_rule = .non_zero, blendMode: Blending_mode_code = .blending_mode_code_normal, clips: [VectorClip] = [],
        transform: CGAffineTransform = .identity
    ) { self.init(subpaths: VectorSegment.filled(path, rule: fillRule, transform: transform), fillColor: fillColor, fillRule: fillRule, blendMode: blendMode, clips: clips) }

    public init(
        stroking path: CGPath, color: SIMD4<Float>, width: CGFloat, cap: CGLineCap = .butt, join: CGLineJoin = .miter, miterLimit: CGFloat = 10, dash: [CGFloat] = [], phase: CGFloat = 0,
        blendMode: Blending_mode_code = .blending_mode_code_normal, clips: [VectorClip] = [], transform: CGAffineTransform = .identity
    ) {
        func outline() -> CGPath {
            let centerline = dash.isEmpty ? path : path.copy(dashingWithPhase: phase, lengths: dash)
            return centerline.copy(strokingWithWidth: width, lineCap: cap, lineJoin: join, miterLimit: miterLimit)
        }
        let subpaths = width.isFinite && width > 0 ? VectorSegment.filled(outline(), rule: .non_zero, transform: transform) : []
        self.init(subpaths: subpaths, fillColor: color, blendMode: blendMode, clips: clips)
    }
}
