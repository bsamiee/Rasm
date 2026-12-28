internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ReconstructionLayout
public import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceShadow: Equatable, Sendable {
    public var toward: SIMD3<Double>
    public var up: SIMD3<Double>? = nil
    public var record: viewport_shadow = .contact
}

@MemberwiseInit(.public) public struct SurfaceReflection: Equatable, Sendable {
    public var plane: ModelPlane? = nil
    public var record: viewport_reflection = .ground
}

extension viewport_occlusion: NativeRecord {}

extension viewport_shadow: NativeRecord {}

extension viewport_reflection: NativeRecord {}

// --- [PRESETS] -------------------------------------------------------------------------

extension viewport_occlusion {
    public static let standard = Self(
        camera: .init(), occlusion: metal_occlusion_parameters(radius: 0.6, thickness: 0.15, power: 1.2, slices: 2, steps: 6, seed: 0, frame: 0),
        filter: metal_occlusion_filter(smoothing: 0.4, normal_power: 8, stride: 2))
}

extension viewport_shadow {
    public static let contact = Self(
        camera: .init(), contact: metal_contact_parameters(bias: 0, thickness: 0.12, growth: 1, soft: SIMD2(0.15, 0.4), clearance: 0, fade: 0.3, steps: 12), sun: packed_float3(x: 0, y: 0, z: 1),
        sun_cosine: 1, up: .init(), reach: 0.8, lift: 0.01, strength: 1, grazing: 0, samples: 1, seed: 0, frame: 0)
}

extension viewport_reflection {
    public static let ground = Self(
        camera: .init(), plane: .init(), environment: SIMD4(0.15, 0.2, 0.28, 1), reach: 12, thickness: 0.25, steps: 32, reflectance: 0.04, tolerance: 0.01, lift: 0.02, roughness: 0.15,
        edge_fade: 0.12, alignment: 0.75, distance_fade: 0.75)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePicture {
    public func occluded(
        _ occlusion: viewport_occlusion = .standard, over scene: (any MTLTexture)? = nil, bouncing light: (any MTLTexture)? = nil, writing results: [viewport_occlusion_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        var record = occlusion
        record.camera = try camera.view(of: points.texture)
        return Pass.Plan(
            viewport_occlusion_plan, record, reading: reading([SurfaceRole(viewport_occlusion_role.scene): scene, SurfaceRole(viewport_occlusion_role.light): light]),
            writing: Dictionary(uniqueKeysWithValues: results.map { role, texture in (SurfaceRole(role), .texture(texture)) }), library: Self.library)
    }

    public func bounced(
        _ light: any MTLTexture, by occlusion: viewport_occlusion = .standard, over history: Frame_history = .live, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil,
        moved objects: [Object_motion] = [], seconds: Float? = nil, into picture: any MTLTexture, following stream: Pass.Plan.Stream, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let arriving = try plane(.rgba16Float, "Viewport.Bounced", graph: &graph)
        let (depth, read) = try depths(graph: &graph)
        let gathered = history.plan(
            seeing: try Frame_motion(camera, after: previous, covering: picture), reading: [.light: arriving, .depth: depth, .normal: normals, .identifiers: identifiers], moved: objects,
            writing: [.picture: picture], seconds: seconds, following: stream)
        return [read, .plan(try occluded(occlusion, bouncing: light, writing: [.bounced: arriving])), .plan(gathered)].compactMap(\.self)
    }

    func depths(graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture, Pass?) {
        switch points {
        case .depths(let texture): return (texture, nil)
        case .positions(let texture):
            let (depths, pass) = try camera.depth(of: texture, in: &graph)
            return (depths, pass)
        }
    }

    public func shadowed(by shadow: SurfaceShadow, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = shadow.record
        (record.camera, record.sun, record.up) = (try camera.view(of: picture), try direction(shadow.toward), try shadow.up.map(direction) ?? record.up)
        return Pass.Plan(
            viewport_shadow_plan, record, reading: reading([SurfaceRole(viewport_shadow_role.scene): scene]), writing: [SurfaceRole(viewport_shadow_role.picture): .texture(picture)],
            library: Self.library)
    }

    public func mirrored(_ reflection: SurfaceReflection = SurfaceReflection(), over scene: any MTLTexture, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = reflection.record
        record.camera = try camera.view(of: picture)
        (record.plane, record.tolerance, record.alignment) = reflection.plane.map { plane in (plane.record(from: camera.origin), record.tolerance, record.alignment) } ?? (record.plane, .infinity, 0)
        return Pass.Plan(
            viewport_reflection_plan, record, reading: reading([SurfaceRole(viewport_reflection_role.scene): scene]), writing: [SurfaceRole(viewport_reflection_role.picture): .texture(picture)],
            library: Self.library)
    }
}
