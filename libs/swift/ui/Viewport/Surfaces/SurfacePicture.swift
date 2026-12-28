public import Effects
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceAppearance: Equatable, Sendable {
    case plain
    case headlit(shade: Float = 0.35)
    case toned(SurfaceTones)
    case measured(SurfaceMeasure, ColorScale, under: SurfaceShade? = nil)
    case exposed(SurfaceExposure, ColorScale, pace: Int = 1)
    case lit(ModelLight)

    var exposure: SurfaceExposure? {
        switch self {
        case .plain, .headlit, .toned, .measured, .lit: nil
        case .exposed(let exposure, _, _): exposure
        }
    }

    var light: ModelLight? {
        switch self {
        case .plain, .headlit, .toned, .measured, .exposed: nil
        case .lit(let light): light
        }
    }
}

@MemberwiseInit(.public) public struct SurfaceTones: Sendable {
    public var record: viewport_tone_table = .captured
    public var table: (any MTLTexture)? = nil
    public var tone: SurfaceMeasure? = nil
}

extension SurfaceTones: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.record, rhs.record) && lhs.table === rhs.table && lhs.tone == rhs.tone } }

extension viewport_relief: NativeRecord {}

@MemberwiseInit(.public) public struct SurfaceLit: Sendable {
    @Init(label: "_") public var radiance: any MTLTexture
    public var depths: any MTLTexture
    public var identities: (any MTLTexture)? = nil
    public var camera: Camera
    public var tolerance: Float = 0.004
}

@MemberwiseInit(.public) public struct SurfacePicture: Sendable {
    public enum Points: Sendable {
        case positions(any MTLTexture)
        case depths(any MTLTexture)

        var role: viewport_surface_role {
            switch self {
            case .positions: .positions
            case .depths: .depths
            }
        }

        var texture: any MTLTexture {
            switch self {
            case .positions(let texture), .depths(let texture): texture
            }
        }
    }

    static let library = Pass.Library.bundle(EffectLibrary.bundle)

    public var points: Points
    public var normals: (any MTLTexture)? = nil
    public var identities: (any MTLTexture)? = nil
    public var tint: (any MTLTexture)? = nil
    public var color: (any MTLTexture)? = nil
    public var light: (any MTLTexture)? = nil
    public var lit: SurfaceLit? = nil
    public var camera: Camera
    public var pixel: Float = 1
    public var colors: [SIMD4<Float>] = []
    public var cuts: [ModelPlane] = []
    @Init(.ignore) var number: @Sendable (Int) -> UInt32? = { material in UInt32(exactly: material) }
}

extension SurfacePicture.Points: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.role == rhs.role && lhs.texture === rhs.texture } }

struct SurfaceRole: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt32

    init(rawValue: UInt32) { self.rawValue = rawValue }

    init(_ role: some RawRepresentable<UInt32>) { rawValue = role.rawValue }
}

private enum Shading {
    case occluded(viewport_occlusion)
    case shadowed(SurfaceShadow)
    case relieved(viewport_relief)

    func plan(of surface: SurfacePicture, over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        switch self {
        case .occluded(let occlusion): try surface.occluded(occlusion, over: scene, writing: [.picture: picture])
        case .shadowed(let shadow): try surface.shadowed(by: shadow, over: scene, into: picture)
        case .relieved(let relief): try surface.relieved(relief, over: scene, into: picture)
        }
    }
}

// --- [TONES] ---------------------------------------------------------------------------

extension viewport_tone_table {
    public static let captured = Self(
        camera: .init(), across: .init(tone: .right, range: SIMD2(-1, 1)), down: .init(tone: .up, range: SIMD2(1, -1)), light: packed_float3(x: 0.4, y: 0.6, z: 0.7), turn: 0, material: 1,
        highlight: 0, shininess: 32, colors: 0)

    public static let lit = Self(
        camera: .init(), across: .init(tone: .light, range: SIMD2(-1, 1)), down: .init(tone: .depth, range: SIMD2(0, .infinity)), light: packed_float3(x: 0.4, y: 0.6, z: 0.7), turn: 0, material: 0.4,
        highlight: 0.5, shininess: 32, colors: 0)
}

extension viewport_relief {
    public static let creased = Self(camera: .init(), pixel: 1, ridge: 0.6, valley: 0.8, edge: 0, reach: 0.5, near_radius: 1, far_radius: 1, far_share: 0)
    public static let edged = Self(camera: .init(), pixel: 1, ridge: 0, valley: 0, edge: 1.4, reach: .infinity, near_radius: 2, far_radius: 8, far_share: 0.45)
}

extension SurfacePicture {
    public func encode(
        _ appearance: SurfaceAppearance = .plain, occlusion: viewport_occlusion? = nil, shadow: SurfaceShadow? = nil, relief: viewport_relief? = nil, reflection: SurfaceReflection? = nil,
        marks: [SurfaceMarks] = [], into picture: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) {
        let steps = [occlusion.map(Shading.occluded), shadow.map(Shading.shadowed), relief.map(Shading.relieved)].compactMap(\.self)
        let planes = try steps.map { _ throws(RenderingError) in try plane(.rgba16Float, "Viewport.Toned", graph: &graph) } + [picture]
        let colored = try colored(as: appearance, into: planes[0], graph: &graph)
        let shaded = try zip(steps, zip(planes, planes.dropFirst())).map { step, pair throws(RenderingError) in Pass.plan(try step.plan(of: self, over: pair.0, into: pair.1)) }
        let mirrored = try reflection.map { reflection throws(RenderingError) in
            let light = try plane(.rgba16Float, "Viewport.Mirrored", graph: &graph)
            return try [Pass.plan(self.mirrored(reflection, over: picture, into: light))] + ImagePresentation().passes(light, into: picture, load: .load)
        }
        let marked = try marks.map { marks throws(RenderingError) in try self.marked(marks, over: picture, graph: &graph) }
        try graph.encode(colored + shaded + (mirrored ?? []) + marked.flatMap(\.self), label: "Viewport.Tones")
    }

    public func lit(by light: SurfaceLit, gain: Float = 1, surroundings: Float = 0, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let record = viewport_lighting(
            camera: try camera.view(of: picture), light: try light.camera.measured(from: camera.origin).view(of: light.radiance), gain: gain, tolerance: light.tolerance, surroundings: surroundings)
        let inputs = reading([
            SurfaceRole(viewport_lit_role.light): light.radiance, SurfaceRole(viewport_lit_role.light_depths): light.depths, SurfaceRole(viewport_lit_role.light_identities): light.identities,
            SurfaceRole(viewport_lit_role.tint): tint, SurfaceRole(viewport_lit_role.scene): scene
        ])
        return Pass.Plan(viewport_lit_plan, record, reading: inputs, writing: [SurfaceRole(viewport_lit_role.picture): .texture(picture)], library: Self.library)
    }

    private func colored(as appearance: SurfaceAppearance, into picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        switch appearance {
        case .plain: return try toned(Self.even(-2, -1), into: picture, graph: &graph)
        case .headlit(let shade): return try toned(Self.even(-shade / max(1 - shade, .ulpOfOne), 1), into: picture, graph: &graph)
        case .toned(let tones): return try toned(tones, into: picture, graph: &graph)
        case .measured(let measure, let scale, let shade):
            let (values, read) = try measured(measure, graph: &graph)
            let light = try shade.map { shade throws(RenderingError) in (shade: shade, measured: try measured(.light(shade.light), graph: &graph)) }
            let colored = try scale.pass(values, covering: .y, lit: light.map { light in (light.measured.values, light.shade.levels) }, into: picture)
            return [read] + [light?.measured.pass].compactMap(\.self) + [colored]
        case .exposed(_, let scale, _):
            switch light {
            case let light?: return [try scale.pass(light, covering: .y, into: picture)]
            case nil: throw .unmet(.requiredInput)
            }
        case .lit(let light):
            let beneath = try self.lit == nil ? picture : plane(.rgba16Float, "Viewport.Unlit", graph: &graph)
            let lit = try self.lit.map { lit throws(RenderingError) in Pass.plan(try self.lit(by: lit, gain: light.gain, surroundings: light.surroundings, over: beneath, into: picture)) }
            return try colored(as: .headlit(shade: light.shade), into: beneath, graph: &graph) + [lit].compactMap(\.self)
        }
    }

    private static func even(_ dark: Float, _ light: Float) -> SurfaceTones {
        var record = viewport_tone_table.captured
        (record.across, record.down) = (.init(tone: .facing, range: SIMD2(dark, light)), .init(tone: .depth, range: SIMD2(0, .infinity)))
        return SurfaceTones(record: record)
    }

    private func toned(_ tones: SurfaceTones, into picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let measured = try tones.tone.map { tone throws(RenderingError) in try self.measured(tone, graph: &graph) }
        let towards = tones.record.light
        var table = tones.record
        (table.camera, table.light) = (try camera.view(of: picture), try direction(SIMD3(Double(towards.x), Double(towards.y), Double(towards.z))))
        table.colors = UInt32(clamping: colors.count)
        let inputs = reading([
            SurfaceRole(viewport_tone_role.table): tones.table, SurfaceRole(viewport_tone_role.color): color, SurfaceRole(viewport_tone_role.measure): measured?.values,
            SurfaceRole(viewport_tone_role.tint): tint
        ])
        let plan = Pass.Plan(reading: inputs, writing: [SurfaceRole(viewport_tone_role.picture): .texture(picture)], library: Self.library) { [table, colors] request, storage, size, refusal in
            unsafe colors.withUnsafeBufferPointer { colors in
                unsafe withUnsafePointer(to: viewport_toning(table: table, colors: colors.baseAddress)) { toning in unsafe viewport_tone_plan(toning, request, storage, size, refusal) }
            }
        }
        return [measured?.pass].compactMap(\.self) + [.plan(plan)]
    }

    public func relieved(_ relief: viewport_relief, over color: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = relief
        (record.camera, record.pixel) = (try camera.view(of: picture), pixel)
        return Pass.Plan(
            viewport_relief_plan, record, reading: reading([SurfaceRole(viewport_relief_role.color): color]), writing: [SurfaceRole(viewport_relief_role.picture): .texture(picture)],
            library: Self.library)
    }

    // --- [MARKS]

    public func inked(_ marks: SurfaceMarks, toned light: (any MTLTexture)? = nil, into ink: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let measured = try marks.tone.measure.map { measure throws(RenderingError) in try self.measured(measure, graph: &graph) }
        let inked = try marks.plan(over: self, toned: marks.tone == .picture ? light : measured?.values, into: ink)
        return inked.map { inked in [measured?.pass, .plan(inked)].compactMap(\.self) } ?? []
    }

    private func marked(_ marks: SurfaceMarks, over picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let ink = try plane(.rgba16Float, "Viewport.Ink", graph: &graph)
        let inked = try inked(marks, toned: picture, into: ink, graph: &graph)
        return try inked.isEmpty ? [] : inked + ImagePresentation().passes(ink, into: picture, load: .load)
    }

    // --- [READINGS]

    public func measured(_ measure: SurfaceMeasure, into values: any MTLTexture) throws(RenderingError) -> Pass.Plan { try measure.plan(over: self, into: values) }

    public func fitted(_ fit: viewport_normal_fit = .scan, into normals: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = fit
        record.camera = try camera.view(of: normals)
        return Pass.Plan(viewport_normal_plan, record, reading: reading(), writing: [SurfaceRole(viewport_normal_role.picture): .texture(normals)], library: Self.library)
    }

    private func measured(_ measure: SurfaceMeasure, graph: inout PassGraph) throws(RenderingError) -> (values: any MTLTexture, pass: Pass) {
        let values = try plane(.rg32Float, "Viewport.Measure", graph: &graph)
        return (values, .plan(try measured(measure, into: values)))
    }

    func reading(_ own: [SurfaceRole: (any MTLTexture)?] = [:]) -> [SurfaceRole: Pass.Plan.Resource?] {
        let surface: [SurfaceRole: (any MTLTexture)?] = [
            SurfaceRole(points.role): points.texture, SurfaceRole(viewport_surface_role.normals): normals, SurfaceRole(viewport_surface_role.identities): identities
        ]
        return surface.merging(own) { _, own in own }.mapValues { texture in texture.map { texture in .texture(texture) } }
    }

    func plane(_ format: MTLPixelFormat, _ label: String, graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        try graph.texture(SurfacePlanes.descriptor(format, width: points.texture.width, height: points.texture.height, usage: [.shaderRead, .shaderWrite]), label: label)
    }
}
