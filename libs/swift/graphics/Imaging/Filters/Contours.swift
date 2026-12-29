internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageContours: Sendable {
    public enum Mark: Sendable {
        case mask(any MTLTexture, above: Float)
        case identity(any MTLTexture)
        case crease(normals: any MTLTexture, radians: Float)
        case silhouette(depth: any MTLTexture, bend: Float)

        fileprivate var marked: (guide: any MTLTexture, record: imaging_contour_mark) {
            switch self {
            case .mask(let picture, let light): (picture, .init(kind: .mask, limit: light))
            case .identity(let numbers):
                switch numbers.pixelFormat {
                case .r8Uint, .r16Uint, .r32Uint, .rg8Uint, .rg16Uint, .rg32Uint, .rgba8Uint, .rgb10a2Uint, .rgba16Uint, .rgba32Uint: (numbers, .init(kind: .unsigned, limit: 0))
                case .r8Sint, .r16Sint, .r32Sint, .rg8Sint, .rg16Sint, .rg32Sint, .rgba8Sint, .rgba16Sint, .rgba32Sint: (numbers, .init(kind: .signed, limit: 0))
                default: (numbers, .init(kind: .fraction, limit: 0))
                }
            case .crease(let normals, let radians): (normals, .init(kind: .crease, limit: radians))
            case .silhouette(let depth, let bend): (depth, .init(kind: .silhouette, limit: bend))
            }
        }
    }

    @MemberwiseInit(.public) public struct Stroke: FieldFollower, Sendable {
        public var line: imaging_contour_line
        public var marks: [Mark]
        public var members: [FieldMember<imaging_contour_line>] = []
    }

    public var strokes: [Stroke]
    public var depth: (any MTLTexture)? = nil
    public var under: (any MTLTexture)? = nil
    public var sheet: imaging_contour_sheet = .init(paper: .zero)
}

extension ImageContours {
    public func plan(
        into drawing: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let chains = try strokes.map { stroke throws(RenderingError) in try AuthoredRecord(stroke.line, stroke.members).chain(on: sheet.canvas, over: drawing, made: made) }
        let marks = strokes.flatMap { $0.marks.map(\.marked) }
        let pictures = marks.map(\.guide) + chains.flatMap(\.pictures)
        try RenderingError.requireDisjoint(pictures, from: drawing)
        let reading = try imaging_contour_role.guide.resources(following: pictures, beside: [.depth: depth, .under: under])
        let fields = chains.map { chain in chain.record.chain }
        let (lines, counts, guides, sheet) = (strokes.map(\.line), strokes.map { stroke in UInt32(stroke.marks.count) }, marks.map(\.record), sheet)
        return Pass.Plan(reading: reading, writing: [.drawing: .texture(drawing)], library: .imaging) { request, storage, size, refusal in
            let arena = RecordArena()
            defer { withExtendedLifetime(arena) {} }
            let rows = unsafe lines.indices.map { index in
                unsafe imaging_contour_stroke(line: lines[index], marks: counts[index], fields: fields[index].isEmpty ? nil : UnsafeRawPointer(arena.copy(fields[index])))
            }
            return rows.withUnsafeBufferPointer { rows in
                guides.withUnsafeBufferPointer { guides in
                    let contours = unsafe imaging_contours(
                        strokes: rows.baseAddress.unsafelyUnwrapped, stroke_count: rows.count, marks: guides.baseAddress.unsafelyUnwrapped, mark_count: guides.count, sheet: sheet)
                    return withUnsafePointer(to: contours) { contours in unsafe imaging_contours_plan(contours, request, storage, size, refusal) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_edge_trace {
    public init(_ source: imaging_edge_source, deviation: Float = 1.6, heights: ClosedRange<Float> = 0.05...0.1, rounds: UInt32 = 4) {
        self.init(source: source, deviation: deviation, low: heights.lowerBound, high: heights.upperBound, rounds: rounds)
    }

    public func plan(of picture: any MTLTexture, into edges: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_edge_trace_plan, self, sampling: [imaging_edge_trace_role.scene: picture], writing: [.edges: edges])
    }
}

extension imaging_edge_matte {
    public func plan(of picture: any MTLTexture, into matte: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_edge_matte_plan, self, sampling: [imaging_edge_matte_role.picture: picture], writing: [.matte: matte])
    }
}

extension imaging_coherent_lines {
    public func plan(of picture: any MTLTexture, along form: (any MTLTexture)? = nil, into drawing: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_coherent_lines_plan, self, sampling: [imaging_coherent_lines_role.picture: picture, .form: form], writing: [.drawing: drawing])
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
    public init(
        paper: SIMD4<Float>, kept: Float = 1, widest: Float = 0, lens: shading_camera_lens = .init(), canvas: imaging_canvas = .pixels, from origin: shading_kernel_origin = .init(),
        in whole: shading_kernel_origin = .init()
    ) { self.init(lens: lens, canvas: canvas, paper: .init(x: paper.x * paper.w, y: paper.y * paper.w, z: paper.z * paper.w, w: paper.w), kept: kept, widest: widest, origin: origin, whole: whole) }
}
