public import Effects
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceAppearance: Equatable, Sendable {
    case plain
    case headlit(shade: Float = 0.35)
    case toned(SurfaceTones)
    case measured(SurfaceMeasure, ColorScale)
}

@MemberwiseInit(.public) public struct SurfaceTones: Sendable {
    public var record: viewport_tone_table = .captured
    public var table: (any MTLTexture)? = nil
    public var tone: SurfaceMeasure? = nil
}

extension SurfaceTones: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.record, rhs.record) && lhs.table === rhs.table && lhs.tone == rhs.tone } }

extension viewport_relief: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

struct SurfacePicture {
    struct Faces {
        let positions: any MTLTexture
        let normals: (any MTLTexture)?
        let identities: any MTLTexture

        var textures: [(any MTLTexture)?] { [positions, normals, identities, nil] }
    }

    let planes: SurfacePlanes
    let camera: Camera
    let pixel: Float
    let cuts: [viewport_plane]
    let colors: (buffer: any MTLBuffer, count: UInt32)
    let number: (Int) -> UInt32?
    var isFaceted = false

    private var faces: Faces { Faces(positions: planes.positions, normals: isFaceted ? nil : planes.normals, identities: planes.identities) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePicture {
    func encode(_ surface: SurfaceAppearance, relief: viewport_relief?, marks: [SurfaceMarks], into picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) {
        let toned = try relief == nil ? picture : plane(.rgba16Float, "Viewport.Toned", graph: &graph)
        let colored = try colored(as: surface, into: toned, graph: &graph)
        let relieved = try relief.map { relief throws(RenderingError) in try self.relieved(relief, over: toned, into: picture) }
        let marked = try marks.map { marks throws(RenderingError) in try self.marked(marks, over: picture, graph: &graph) }
        try graph.encode(colored + [relieved].compactMap(\.self) + marked.flatMap(\.self), label: "Viewport.Tones")
    }

    // --- [TONES]

    private func colored(as surface: SurfaceAppearance, into picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        switch surface {
        case .plain: return try toned(Self.even(-2, -1), into: picture, graph: &graph)
        case .headlit(let shade): return try toned(Self.even(-shade / max(1 - shade, .ulpOfOne), 1), into: picture, graph: &graph)
        case .toned(let tones): return try toned(tones, into: picture, graph: &graph)
        case .measured(let measure, let scale):
            let values = try plane(.rg32Float, "Viewport.Measure", graph: &graph)
            return [try measure.pass(over: faces, from: camera, into: values), try scale.pass(values, covering: .y, into: picture)]
        }
    }

    private static func even(_ dark: Float, _ light: Float) -> SurfaceTones {
        var record = viewport_tone_table.captured
        (record.across, record.down) = (.init(tone: .facing, range: SIMD2(dark, light)), .init(tone: .depth, range: SIMD2(0, .infinity)))
        return SurfaceTones(record: record)
    }

    private func toned(_ tones: SurfaceTones, into picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let measured = try tones.tone.map { tone throws(RenderingError) in
            let values = try plane(.rg32Float, "Viewport.Measure", graph: &graph)
            return (values: values, pass: try tone.pass(over: faces, from: camera, into: values))
        }
        var record = tones.record
        (record.camera, record.colors) = (try camera.view(of: picture), colors.count)
        let bindings = Pass.bindings([picture] + faces.textures + [tones.table, nil, measured?.values], buffers: [.value(record), .buffer(colors.buffer)])
        return [measured?.pass].compactMap(\.self) + [Pass("viewport_toned", bindings: bindings, library: .bundle(EffectLibrary.bundle))]
    }

    private func relieved(_ relief: viewport_relief, over color: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass {
        var record = relief
        (record.camera, record.pixel) = (try camera.view(of: picture), pixel)
        return Pass("viewport_relieved", bindings: Pass.bindings([picture] + faces.textures + [color], buffers: [.value(record)]), library: .bundle(EffectLibrary.bundle))
    }

    // --- [MARKS]

    private func marked(_ marks: SurfaceMarks, over picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let rows = try marks.marks(numbering: number)
        let ink = try plane(.rgba16Float, "Viewport.Ink", graph: &graph)
        var record = marks.record
        (record.camera, record.pixel, record.count) = (try camera.view(of: ink), pixel, UInt32(rows.count))
        let origin = SIMD3<Double>(Double(record.frame.origin.x), Double(record.frame.origin.y), Double(record.frame.origin.z))
        let placed = viewport_plane(origin: packed_float3(camera.scene(origin)), across: record.frame.across, up: record.frame.up)
        record.frame = marks.plane.map { plane in plane.record(in: camera) } ?? placed
        let tone: (picture: (any MTLTexture)?, passes: [Pass])
        switch marks.tone {
        case .full: tone = (nil, [])
        case .picture: tone = (picture, [])
        case .measured(let measure):
            let values = try plane(.rg32Float, "Viewport.Measure", graph: &graph)
            record.weights = packed_float3(x: 1, y: 0, z: 0)
            tone = (values, [try measure.pass(over: faces, from: camera, into: values)])
        }
        let buffers: [Pass.Argument] = [.value(record), .array(rows), .array(cuts.isEmpty ? [record.frame] : cuts)]
        let drawn = Pass("viewport_marked", bindings: Pass.bindings([ink] + faces.textures + [tone.picture], buffers: buffers), library: .bundle(EffectLibrary.bundle))
        return rows.isEmpty ? [] : tone.passes + [drawn] + (try ImagePresentation().passes(ink, into: picture, load: .load))
    }

    private func plane(_ format: MTLPixelFormat, _ label: String, graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: planes.positions.width, height: planes.positions.height, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        return try graph.texture(descriptor, label: label)
    }
}
