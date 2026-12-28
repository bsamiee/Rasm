public import EffectsLayout
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ReconstructionLayout
public import Rendering
internal import ShadingLayout

// --- [OCCLUSION] -----------------------------------------------------------------------

extension viewport_occlusion: CameraRecord {
    public static let function = "viewport_occluded"

    public static let standard = Self(
        camera: .init(), occlusion: metal_occlusion_parameters(radius: 0.6, thickness: 0.15, power: 1.2, slices: 2, steps: 6, seed: 0, frame: 0),
        filter: metal_occlusion_filter(smoothing: 0.4, normal_power: 8, stride: 2))

    public func passes(
        _ surface: ViewportSurfaces, camera: Camera, over picture: (any MTLTexture)? = nil, bouncing light: (picture: any MTLTexture, bounced: any MTLTexture)? = nil,
        open: (any MTLTexture)? = nil, through intermediate: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try target.requireExtent(of: [intermediate] + [picture, light?.picture, light?.bounced, open].compactMap(\.self))
        let searched = (1...UInt32(metal_occlusion_most_slices)).contains(occlusion.slices) && (1...UInt32(metal_occlusion_most_steps)).contains(occlusion.steps)
        try RenderingError.require(searched && [occlusion.radius, occlusion.thickness, occlusion.power].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
        let record = try seen(from: camera, in: target)
        return [
            try record.pass(into: intermediate, reading: surface.textures, tables: [light?.picture, surface.places.depth, open, light?.bounced, surface.identity]),
            try record.pass("viewport_occlusion_filtered", into: target, reading: [intermediate, surface.places.position, picture, surface.places.depth])
        ]
    }
}

extension viewport_shadow: CameraRecord {
    public static let function = "viewport_shadowed"

    public static let contact = Self(
        camera: .init(), contact: metal_contact_parameters(bias: 0, thickness: 0.12, growth: 1, soft: SIMD2(0.15, 0.4), clearance: 0, fade: 0.3, steps: 12), sun: packed_float3(x: 0.4, y: 0.7, z: 0.5),
        sun_cosine: 1, up: .init(), reach: 0.8, lift: 0.01, strength: 1, grazing: 0, samples: 1, seed: 0, frame: 0)

    public func pass(_ surface: ViewportSurfaces, over picture: (any MTLTexture)? = nil, camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(sun)
        try RenderingError.require(1...UInt32(viewport_shadow_most_samples) ~= samples, .capacity(Int(samples), limit: Int(viewport_shadow_most_samples)))
        try RenderingError.require(1...UInt32(metal_shadow_most_steps) ~= contact.steps, .capacity(Int(contact.steps), limit: Int(metal_shadow_most_steps)))
        try RenderingError.require(reach.isFinite && reach >= 0 && strength.isFinite, .parameters)
        return try seen(from: camera, in: target).with { $0.sun = direction }.pass(into: target, reading: [surface.places.position, picture, surface.worldNormal, surface.places.depth, surface.identity])
    }
}

// --- [REFLECTION] ----------------------------------------------------------------------

extension viewport_reflection: CameraRecord {
    public static let function = "viewport_reflected"

    public static let ground = Self(
        camera: .init(), plane: .init(), environment: SIMD4(0.15, 0.2, 0.28, 1), reach: 12, thickness: 0.25, steps: 32, reflectance: 0.04, tolerance: 0.01, lift: 0.02, roughness: 0.15, edge_fade: 0.12,
        alignment: 0.75, distance_fade: 0.75)

    public func pass(
        _ surface: ViewportSurfaces, on plane: ViewportPlane? = nil, depth: any MTLTexture, color: any MTLTexture, camera: Camera, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let record = try seen(from: camera, in: target).with { mirror in
            mirror.plane = plane?.uniforms ?? mirror.plane
            mirror.tolerance = plane == nil ? .infinity : mirror.tolerance
            mirror.alignment = plane == nil ? 0 : mirror.alignment
        }
        return try record.pass(into: target, reading: surface.textures + [depth], tables: [color, surface.places.depth, surface.identity])
    }
}

// --- [UPSCALING] -----------------------------------------------------------------------

extension TemporalUpscaler {
    public func passes(
        color: any MTLTexture, depth: any MTLTexture, camera: Camera, after previous: (camera: Camera, time: Double)?, at time: Double, jitter: SIMD2<Float> = .zero,
        into target: any MTLTexture, in graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let motion = try graph.effectTexture(like: color, format: .rg16Float, label: "Viewport.Motion")
        let view = try Frame_motion(camera, after: previous?.camera, covering: color, jitter: jitter)
        let frame = Frame(color: color, depth: depth, motion: motion, into: target, at: time, previousTime: previous?.time, jitter: jitter, depthReversed: camera.order == .reversed)
        return [.plan(Frame_history.live.plan(seeing: view, reading: [.depth: depth], writing: [.motion: motion])), .upscale(frame, using: self)]
    }
}

// --- [DEPTH_PYRAMID] -------------------------------------------------------------------

extension Camera {
    private enum DepthPyramid {}

    public func depthPyramid(of surface: ViewportSurfaces, session: ComputeEffectSession, in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let (width, height) = (surface.worldPosition.width, surface.worldPosition.height)
        let distances = try graph.effectTexture(like: surface.worldPosition, format: .r32Float, label: "Viewport.Distances")
        let pyramid = try session.pyramid(of: DepthPyramid.self, width: width, height: height, pixelFormat: .r32Float, in: graph)
        let measured = EffectLibrary.pass(
            "viewport_distances", textures: [distances, surface.places.position, surface.places.depth], buffers: [.value(try view(width: width, height: height))])
        try graph.encode([measured] + ImagePyramid.passes(of: distances, into: pyramid.levels, reduction: .minimum), label: "Viewport.DepthPyramid")
        return pyramid.texture
    }
}
