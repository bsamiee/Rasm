internal import Algorithms
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageEdges: Sendable {
    public enum Magnitude: Sendable {
        case maximum
        case rootSumOfSquares
    }

    public static func response(of source: any MTLTexture, operators: [ImageConvolution], magnitude: Magnitude, gain: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([source], target)
        let bank = ImageConvolution.sharingWindow(operators)
        let weights = bank.flatMap(\.weights)
        try RenderingError.require(gain.isFinite && operators.dropFirst().allSatisfy { held in held.across == operators[0].across && held.down == operators[0].down }, .parameters)
        try RenderingError.require(weights.count <= Convolution.tapLimit, .capacity(weights.count, limit: Convolution.tapLimit))
        let strongest: UInt32 =
            switch magnitude {
            case .maximum: 1
            case .rootSumOfSquares: 0
            }
        return switch (bank.first, UInt32(exactly: bank.count)) {
        case (let first?, let count?):
            [
                try first.sweep(
                    weights: target.device.buffer(copying: weights.span), into: target, reading: source, function: "imaging_edge_response",
                    parameters: .value(imaging_edge_filters(window: first.window, count: count, strongest: strongest, gain: gain)))
            ]
        default: throw .unmet(.parameters)
        }
    }
}

@MemberwiseInit(.public) public struct ImageContours: Sendable {
    public enum Mark: Sendable {
        case mask(any MTLTexture, above: Float)
        case identity(any MTLTexture)
        case crease(normals: any MTLTexture, radians: Float)
        case silhouette(depth: any MTLTexture, bend: Float)

        fileprivate var guide: any MTLTexture {
            switch self {
            case .mask(let picture, _), .identity(let picture), .crease(let picture, _), .silhouette(let picture, _): picture
            }
        }

        fileprivate var record: imaging_contour_mark {
            switch self {
            case .mask(_, let light): .init(kind: .mask, limit: light)
            case .identity(let numbers):
                switch numbers.pixelFormat {
                case .r8Uint, .r16Uint, .r32Uint, .rg8Uint, .rg16Uint, .rg32Uint, .rgba8Uint, .rgb10a2Uint, .rgba16Uint, .rgba32Uint: .init(kind: .unsigned, limit: 0)
                case .r8Sint, .r16Sint, .r32Sint, .rg8Sint, .rg16Sint, .rg32Sint, .rgba8Sint, .rgba16Sint, .rgba32Sint: .init(kind: .signed, limit: 0)
                default: .init(kind: .fraction, limit: 0)
                }
            case .crease(_, let radians): .init(kind: .crease, limit: radians)
            case .silhouette(_, let bend): .init(kind: .silhouette, limit: bend)
            }
        }
    }

    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public var line: imaging_contour_line
        public var marks: [Mark]
        public var following: [FieldMember<imaging_contour_line>] = []
    }

    public var strokes: [Stroke]
    public var depth: (any MTLTexture)? = nil
    public var under: (any MTLTexture)? = nil
    public var sheet: imaging_contour_sheet = .init(paper: .zero)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_edge_trace {
    public init(_ source: imaging_edge_source, deviation: Float = 1.6, heights: ClosedRange<Float> = 0.05...0.1, rounds: UInt32 = 4) {
        self.init(source: source, deviation: deviation, low: heights.lowerBound, high: heights.upperBound, rounds: rounds)
    }

    public func plan(of picture: any MTLTexture, into edges: any MTLTexture) -> Pass.Plan {
        Pass.Plan(imaging_edge_trace_plan, self, reading: [imaging_edge_trace_role.scene: .texture(picture)], writing: [.edges: .texture(edges)], library: .imaging)
    }
}

extension imaging_contour_line {
    public init(_ color: SIMD4<Float>, width: Float, meters: Float = 0, alignment: Float = 0, wobble: Float = 0, breaks: Float = 0, spacing: Float = 0, seed: UInt32 = 0) {
        self.init(
            color: .init(x: color.x * color.w, y: color.y * color.w, z: color.z * color.w, w: color.w), width: width, meters: meters, alignment: alignment, wobble: wobble, breaks: breaks,
            spacing: spacing, seed: seed)
    }
}

extension imaging_contour_sheet {
    public init(paper: SIMD4<Float>, kept: Float = 1, lens: shading_camera_lens = .init(), canvas: imaging_canvas = .pixels) {
        self.init(lens: lens, canvas: canvas, paper: .init(x: paper.x * paper.w, y: paper.y * paper.w, z: paper.z * paper.w, w: paper.w), kept: kept)
    }
}

extension ImageContours {
    public func plan(
        into drawing: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let chains = try strokes.map { stroke throws(RenderingError) in try AuthoredRecord(stroke.line, stroke.following).chain(on: sheet.canvas, over: drawing, made: made) }
        let marks = strokes.flatMap(\.marks)
        let pictures = marks.map(\.guide) + chains.flatMap(\.pictures)
        try RenderingError.requireDisjoint(pictures, from: drawing)
        let read = pictures.enumerated().compactMap { index, texture in
            imaging_contour_role(rawValue: imaging_contour_role.guide.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource?.some(.texture(texture))) }
        }
        let reading = Dictionary(uniqueKeysWithValues: read).merging([.depth: depth.map { .texture($0) }, .under: under.map { .texture($0) }]) { _, own in own }
        let starts = chains.reductions(0) { start, chain in RecordArena.aligned(start + chain.record.chain.count) }.dropLast()
        let bytes = chains.reduce(into: Data()) { bytes, chain in bytes += Data(count: RecordArena.aligned(bytes.count) - bytes.count) + chain.record.chain }
        let places = zip(starts, chains).map { start, chain in chain.record.chain.isEmpty ? nil : start }
        let (lines, counts, guides, sheet) = (strokes.map(\.line), strokes.map { stroke in UInt32(stroke.marks.count) }, marks.map(\.record), sheet)
        return Pass.Plan(reading: reading, writing: [.drawing: .texture(drawing)], library: .imaging) { request, storage, size, refusal in
            unsafe bytes.withUnsafeBytes { bytes in
                let rows = unsafe lines.indices.map { index in
                    unsafe imaging_contour_stroke(line: lines[index], marks: counts[index], fields: places[index].map { start in unsafe bytes.baseAddress.unsafelyUnwrapped + start })
                }
                return unsafe rows.withUnsafeBufferPointer { rows in
                    unsafe guides.withUnsafeBufferPointer { guides in
                        let contours = unsafe imaging_contours(
                            strokes: rows.baseAddress.unsafelyUnwrapped, stroke_count: rows.count, marks: guides.baseAddress.unsafelyUnwrapped, mark_count: guides.count, sheet: sheet)
                        return unsafe withUnsafePointer(to: contours) { contours in unsafe imaging_contours_plan(contours, request, storage, size, refusal) }
                    }
                }
            }
        }
    }
}
