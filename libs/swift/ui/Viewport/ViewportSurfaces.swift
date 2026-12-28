internal import Darwin
public import Effects
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import ReconstructionLayout
public import Rendering
public import ShadingLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportSurfaces: Sendable {
    public enum Points: Sendable {
        case positions(any MTLTexture)
        case depths(any MTLTexture)

        var texture: any MTLTexture {
            switch self {
            case .positions(let texture), .depths(let texture): texture
            }
        }

        var areDepths: Bool {
            switch self {
            case .positions: false
            case .depths: true
            }
        }

        func bound(at positions: some RawRepresentable<UInt32>, or depths: some RawRepresentable<UInt32>) -> [SurfaceRole: Pass.Plan.Resource?] {
            switch self {
            case .positions(let texture): [SurfaceRole(positions): .texture(texture)]
            case .depths(let texture): [SurfaceRole(depths): .texture(texture)]
            }
        }
    }

    static let library = Pass.Library.bundle(EffectLibrary.bundle)

    public var points: Points
    public var normals: (any MTLTexture)? = nil
    public var identities: (any MTLTexture)? = nil
    public var color: (any MTLTexture)? = nil
    public var camera: Camera
    public var pixel: Float = 1
    public var cuts: [ViewportPlane] = []
}

struct SurfaceRole: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt32

    init(rawValue: UInt32) { self.rawValue = rawValue }

    init(_ role: some RawRepresentable<UInt32>) { rawValue = role.rawValue }
}

extension viewport_occlusion: NativeRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable {}

// --- [ROLES] ---------------------------------------------------------------------------

extension ViewportSurfaces {
    var bound: [SurfaceRole: Pass.Plan.Resource?] {
        let planes: [SurfaceRole: Pass.Plan.Resource?] = [
            SurfaceRole(viewport_surface_role.normals): normals.map { texture in .texture(texture) }, SurfaceRole(viewport_surface_role.identities): identities.map { texture in .texture(texture) }
        ]
        return points.bound(at: viewport_surface_role.positions, or: viewport_surface_role.depths).merging(planes) { points, _ in points }
    }

    func reading<Role: RawRepresentable<UInt32> & Hashable>(_ own: [Role: (any MTLTexture)?]) -> [SurfaceRole: Pass.Plan.Resource?] {
        bound.merging(own.map { role, texture -> (SurfaceRole, Pass.Plan.Resource?) in (SurfaceRole(role), texture.map { texture in .texture(texture) }) }) { _, own in own }
    }

    func writing<Role: RawRepresentable<UInt32> & Hashable>(_ results: [Role: any MTLTexture]) -> [SurfaceRole: Pass.Plan.Resource] {
        Dictionary(uniqueKeysWithValues: results.map { role, texture in (SurfaceRole(role), .texture(texture)) })
    }

    func depths(graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        switch points {
        case .depths(let texture): return texture
        case .positions(let texture):
            let (depths, pass) = try camera.depth(of: texture, in: &graph)
            try graph.encode([pass], label: "Viewport.Depth")
            return depths
        }
    }

    static func plane(
        _ format: MTLPixelFormat, _ size: SIMD2<Int>, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], label: String, graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size.x, height: size.y, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = (usage, .private)
        return try graph.texture(descriptor, label: label)
    }
}

extension Camera {
    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let texture = try ViewportSurfaces.plane(.depth32Float, SIMD2(positions.width, positions.height), usage: [.renderTarget, .shaderRead], label: "Viewport.Depth", graph: &graph)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: ViewportSurfaces.library), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.texture(0): .texture(positions), .buffer(0): .value(try view(of: positions))],
            state: RenderState(depthStencil: try positions.device.depthStencilState(.always, writes: true)))
        return (texture, .render(descriptor: descriptor, label: "Viewport.Depth") { draw })
    }
}

// --- [MEASURES] ------------------------------------------------------------------------

extension ViewportSurfaces {
    public func measured(_ measure: viewport_measure, under lamps: [shading_light] = [], behind scene: Points? = nil, into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try measured(measure, under: lamps, behindNearest: [scene].compactMap(\.self), into: values)
    }

    func measured(_ measure: viewport_measure, under lamps: [shading_light] = [], behindNearest scenes: [Points], into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = measure
        let isFree = measure.reading == .light && measure.axis.vector == .zero
        record.axis = try isFree ? measure.axis : measure.axis.unit()
        let level: SIMD3<Float> = measure.north.vector - record.axis.vector * simd_dot(measure.north.vector, record.axis.vector)
        record.north = try measure.reading == .heading ? packed_float3(level).unit() : measure.north
        (record.camera, record.lamps) = (try camera.view(of: values), UInt32(clamping: lamps.count))
        let hiding: [SurfaceRole: Pass.Plan.Resource?] = scenes.map { scene in scene.bound(at: viewport_measure_role.scene, or: viewport_measure_role.scene_depths) }.reduce([:]) { held, next in held.merging(next) { _, next in next } }
        return Pass.Plan(reading: bound.merging(hiding) { _, scene in scene }, writing: writing([viewport_measure_role.picture: values]), library: Self.library) {
            [record] request, storage, size, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                unsafe withUnsafePointer(to: viewport_measuring(measure: record, lamps: lamps.baseAddress)) { measuring in unsafe viewport_measure_plan(measuring, request, storage, size, refusal) }
            }
        }
    }

    public func colored(
        by measure: viewport_measure, in colors: ColorScale, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil, into picture: any MTLTexture,
        resolving context: EffectContext = .idle, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let values = try Self.plane(.rg32Float, SIMD2(picture.width, picture.height), label: "Viewport.Measure", graph: &graph)
        return [.plan(try measured(measure, into: values)), try colors.pass(values, covering: .y, lit: light, into: picture, resolving: context)]
    }

    // --- [TONES]

    public func toned(_ tones: viewport_tone_table, by table: (any MTLTexture)? = nil, measuring values: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = tones
        (record.camera, record.light, record.colors) = (try camera.view(of: picture), try tones.light.unit(), 0)
        let inputs: [viewport_tone_role: (any MTLTexture)?] = [.table: table, .color: color, .measure: values]
        return Pass.Plan(reading: reading(inputs), writing: writing([viewport_tone_role.picture: picture]), library: Self.library) { [record] request, storage, size, refusal in
            unsafe withUnsafePointer(to: viewport_toning(table: record, colors: nil)) { toning in unsafe viewport_tone_plan(toning, request, storage, size, refusal) }
        }
    }

    public func relieved(_ relief: viewport_relief, over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = relief.held
        (record.camera, record.pixel) = (try camera.view(of: picture), pixel)
        return Pass.Plan(
            unsafe viewport_relief_plan, record, reading: reading([viewport_relief_role.color: scene]), writing: writing([viewport_relief_role.picture: picture]), library: Self.library)
    }

    // --- [VISIBILITY]

    public func occluded(
        _ occlusion: viewport_occlusion = .standard, over scene: (any MTLTexture)? = nil, bouncing light: (any MTLTexture)? = nil, writing results: [viewport_occlusion_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        var record = occlusion.held
        (record.camera, record.filter.pixel) = (try camera.view(of: points.texture), pixel)
        let inputs: [viewport_occlusion_role: (any MTLTexture)?] = [.scene: scene, .light: light]
        return Pass.Plan(unsafe viewport_occlusion_plan, record, reading: reading(inputs), writing: writing(results), library: Self.library)
    }

    public func bounced(
        _ light: any MTLTexture, by occlusion: viewport_occlusion = .standard, over history: reconstruction_frame_history = .live, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil,
        moved objects: [reconstruction_object_motion] = [], seconds: Float? = nil, into picture: any MTLTexture, following stream: Pass.Plan.Stream, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let arriving = try Self.plane(.rgba16Float, SIMD2(picture.width, picture.height), label: "Viewport.Bounced", graph: &graph)
        let gathered = history.plan(
            seeing: try reconstruction_frame_motion(camera, after: previous, covering: picture),
            reading: [.light: arriving, .depth: try depths(graph: &graph), .normal: normals, .identifiers: identifiers], moved: objects, writing: [.picture: picture], seconds: seconds, following: stream)
        return [.plan(try occluded(occlusion, bouncing: light, writing: [.bounced: arriving])), .plan(gathered)]
    }

    public func shadowed(_ shadow: viewport_shadow = .contact, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = shadow.held
        (record.camera, record.sun) = (try camera.view(of: picture), try shadow.sun.unit())
        return Pass.Plan(
            unsafe viewport_shadow_plan, record, reading: reading([viewport_shadow_role.scene: scene]), writing: writing([viewport_shadow_role.picture: picture]), library: Self.library)
    }

    public func mirrored(
        _ reflection: viewport_reflection = .ground, on plane: ViewportPlane? = .ground, over scene: any MTLTexture, into picture: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        var record = reflection.held
        record.camera = try camera.view(of: picture)
        switch plane {
        case let plane?: record.plane = plane.record(from: camera.origin)
        case nil: (record.tolerance, record.alignment) = (.infinity, 0)
        }
        return Pass.Plan(
            unsafe viewport_reflection_plan, record, reading: reading([viewport_reflection_role.scene: scene]), writing: writing([viewport_reflection_role.picture: picture]), library: Self.library)
    }
}

// --- [SCALES] --------------------------------------------------------------------------

extension ColorScale {
    public static func reflectionLines(
        _ cycles: Float = 12, softness: Float = 0.12, dark: EffectColor = .light(SIMD4(0.08, 0.08, 0.08, 1)), light: EffectColor = .light(SIMD4(0.95, 0.95, 0.95, 1))
    ) -> Self {
        let turns: Float = min(max(cycles, 1), Float(field_rows_limit / 16))
        let fade: Float = min(max(softness, 0), 0.25)
        let last = Int(2 * turns)
        let stops = (-last...last).reversed().flatMap { edge -> [Stop] in
            let middle = Float(edge) / 2
            let sides: [(phase: Float, stripe: Int)] = [(middle + fade, edge), (middle - fade, edge - 1)]
            return sides.map { side in
                let height: Float = min(max(side.phase / turns, -1), 1)
                return Stop(share: acos(height) / .pi, color: side.stripe.isMultiple(of: 2) ? dark : light)
            }
        }
        return Self(scale: shading_value_scale(from: 0, to: .pi), stops: stops, blend: .linear)
    }
}

extension MTLDevice {
    public func toneTable(from cool: SIMD3<Float>, to warm: SIMD3<Float>, columns: Int = 64) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: max(2, columns), height: 1, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = (.shaderRead, .shared)
        let table = try texture(descriptor, label: "Viewport.Tones")
        let (first, last) = (shading_rgb_to_oklab(packed_float3(cool)), shading_rgb_to_oklab(packed_float3(warm)))
        let texels = (0..<table.width).map { column -> SIMD4<Float16> in
            let share = Float(column) / Float(table.width - 1)
            let lab: SIMD3<Float> = simd_mix(first.vector, last.vector, SIMD3(repeating: share))
            let color = shading_oklab_to_rgb(packed_float3(lab))
            return SIMD4<Float16>(SIMD4(simd_max(color.vector, .zero), 1))
        }
        texels.withUnsafeBytes { bytes in
            unsafe table.replace(region: MTLRegionMake2D(0, 0, table.width, 1), mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: bytes.count)
        }
        return table
    }
}
