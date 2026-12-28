public import EffectsLayout
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ReconstructionLayout
public import Rendering
public import ShadingLayout

// --- [OCCLUSION] -----------------------------------------------------------------------

extension metal_occlusion_filter { public static let standard = Self(smoothing: 0.4, normal_power: 8, stride: 2) }

extension shader_occlusion: CameraRecord {
    public static let function = "viewport_ambient_occlusion"

    public static let standard = Self(camera: .init(), occlusion: metal_occlusion_parameters(radius: 0.6, thickness: 0.15, power: 1.2, slices: 2, steps: 6, seed: 0, frame: 0))

    public func passes(
        _ surface: ViewportSurfaces, camera: ViewportCamera, filter: metal_occlusion_filter = .standard, bouncing light: (picture: any MTLTexture, bounced: any MTLTexture)? = nil,
        through intermediate: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let illumination = [light?.picture, light?.bounced]
        try target.requireExtent(of: [intermediate] + illumination.compactMap(\.self))
        let record = try seen(from: camera, in: target)
        let filtered: [(any MTLTexture)?] = [target, intermediate] + surface.textures
        return [
            try record.pass(into: intermediate, reading: surface.textures, tables: illumination),
            EffectLibrary.pass("viewport_occlusion_filter", textures: filtered, buffers: [.value(filter)])
        ]
    }
}

extension shader_contact_shadow: CameraRecord {
    public static let function = "viewport_contact_shadow"

    public static let standard = Self(
        camera: .init(), light: SIMD3(0.4, 0.7, 0.5), contact: metal_contact_parameters(bias: 0, thickness: 0.12, growth: 1, soft: SIMD2(0.15, 0.4), clearance: 0, fade: 0.3, steps: 12), length: 0.8,
        normal_bias: 0.01, seed: 0)

    public func pass(_ surface: ViewportSurfaces, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(light)
        return try seen(from: camera, in: target).with { $0.light = direction }.pass(into: target, reading: surface.textures)
    }
}

// --- [DEPTH_CUES] ----------------------------------------------------------------------

extension shader_cavity: CameraRecord {
    public static let function = "viewport_cavity_shade"

    public static let standard = Self(camera: .init(), ridge: 0.6, valley: 0.8, stride: 1, reach: 0.5)

    public func pass(_ surface: ViewportSurfaces, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).pass(into: target, reading: surface.textures + [color])
    }
}

extension shader_eye_dome: CameraRecord {
    public static let function = "viewport_eye_dome_shade"

    public static let standard = Self(camera: .init(), strength: 1.4, near_radius: 2, far_radius: 8, far_share: 0.45)

    public func pass(depth: any MTLTexture, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(depth.pixelFormat.isDepth, .pixelFormat(depth.pixelFormat))
        return try seen(from: camera, in: target).pass(into: target, reading: [depth, color])
    }
}

extension shader_occluded_ghost: CameraRecord {
    public static let function = "viewport_occluded_ghost"

    public static let standard = Self(camera: .init(), tint: SIMD4(0.2, 0.75, 1, 0.85), bias: 0.02, spacing: 6, dot_radius: 0.35, outline: 2)

    public func pass(of selected: any MTLTexture, behind scene: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).pass(into: target, reading: [scene, selected])
    }
}

// --- [REFLECTION] ----------------------------------------------------------------------

extension shader_ground_reflection: CameraRecord {
    public static let function = "viewport_ground_reflection"

    public static let standard = Self(
        camera: .init(), plane: .init(), environment: SIMD4(0.15, 0.2, 0.28, 1), reach: 12, thickness: 0.25, steps: 32, reflectance: 0.04, plane_tolerance: 0.01, normal_bias: 0.02, roughness: 0.15,
        edge_fade: 0.12, normal_alignment: 0.75, distance_fade_start: 0.75)

    public func pass(
        _ surface: ViewportSurfaces, on ground: ViewportPlane, depth: any MTLTexture, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture
    ) throws(RenderingError) -> Pass { try seen(from: camera, in: target).with { $0.plane = ground.uniforms }.pass(into: target, reading: surface.textures + [depth], tables: [color]) }
}

// --- [HISTORY] -------------------------------------------------------------------------

public struct AccumulatedView: Sendable {
    public let color: any MTLTexture
    public let state: any MTLTexture
    public let surface: any MTLTexture

    public init(color: any MTLTexture, state: any MTLTexture, surface: any MTLTexture) throws(RenderingError) {
        try color.requireExtent(of: [state, surface])
        try state.requireFormat(in: [.rgba16Float, .rgba32Float])
        try surface.requireFormat(in: [.rg32Uint])
        (self.color, self.state, self.surface) = (color, state, surface)
    }

    public func accumulating(
        _ picture: any MTLTexture, depth: any MTLTexture, normals: (any MTLTexture)? = nil, motion: (any MTLTexture)? = nil, field: motion_field? = nil, camera: ViewportCamera,
        onto previous: Self? = nil, settings: metal_accumulation = .resting
    ) throws(RenderingError) -> Pass {
        try color.requireExtent(of: [picture, depth] + [normals].compactMap(\.self))
        let started = settings.with(halfLife: previous == nil ? 0 : settings.half_life)
        let vectors = motion.map { [.rg8Snorm, .rg16Snorm, .rg16Float, .rg32Float].contains($0.pixelFormat) } ?? false
        let frame = motion_field(across: frame_motion_field.across, down: frame_motion_field.down, span: frame_motion_field.span, moment: 0, confident: vectors ? 0 : 1, fit: .stretched)
        let record = History_parameters(accumulation: started, depth: try camera.view(of: color).depth, motion: field ?? frame)
        let textures: [(any MTLTexture)?] = [color, state, surface, picture, motion, depth, normals, previous?.color, previous?.state, previous?.surface]
        return EffectLibrary.pass("history_accumulate", textures: textures, buffers: [.value(record)])
    }

    public func filtered(through intermediate: Self, into target: Self, rounds: Int = 4, settledAfter samples: Float = 32, settings: metal_accumulation) throws(RenderingError) -> [Pass] {
        try color.requireExtent(of: [intermediate.color, target.color])
        try RenderingError.require(rounds > 0 && rounds < Int32.bitWidth && samples > 0, .parameters)
        let written = (1...rounds).map { round in (rounds - round).isMultiple(of: 2) ? target : intermediate }
        return zip([self] + written, written).enumerated().map { round, views in
            let record = History_filter(accumulation: settings, settled: samples, stride: 1 << round)
            return EffectLibrary.pass("history_filter", textures: [views.1.color, views.1.state, views.0.color, views.0.state, surface], buffers: [.value(record)])
        }
    }
}

extension metal_accumulation {
    public static let resting = Self(interval: 1, half_life: .infinity, response: 1, clip: .infinity, certainty: .infinity, separation: 0.01, turn: 0.5, exposure: 1)

    fileprivate func with(halfLife: Float) -> Self {
        Self(interval: interval, half_life: halfLife, response: response, clip: clip, certainty: certainty, separation: separation, turn: turn, exposure: exposure)
    }
}

extension TemporalUpscaler {
    public func passes(
        color: any MTLTexture, depth: any MTLTexture, camera: ViewportCamera, after previous: (camera: ViewportCamera, time: Double)?, at time: Double, jitter: SIMD2<Float> = .zero,
        into target: any MTLTexture, in graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let motion = try graph.effectTexture(like: color, format: .rg16Float, label: "Viewport.Motion")
        let current = try camera.view(width: color.width, height: color.height, jitter: jitter)
        let velocity = Frame_motion(current: current, previous: try previous?.camera.view(of: color).camera ?? current.camera, objects: 0)
        let frame = Frame(color: color, depth: depth, motion: motion, into: target, at: time, previousTime: previous?.time, jitter: jitter, depthReversed: camera.order == .reversed)
        return try velocity.passes(from: depth, into: motion) + [.upscale(frame, using: self)]
    }
}

// --- [DEPTH_PYRAMID] -------------------------------------------------------------------

extension ViewportCamera {
    private enum DepthPyramid {}

    public func depthPyramid(of positions: any MTLTexture, session: ComputeEffectSession, in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let pyramid = try session.pyramid(of: DepthPyramid.self, width: positions.width, height: positions.height, pixelFormat: .r32Float, in: graph)
        let reducing = (name: "viewport_depth_pyramid", library: Pass.Library.bundle(EffectLibrary.bundle), settings: Pass.Argument?.some(.value(try view(of: positions))))
        try graph.encode(try ImagePyramid.passes(of: positions, into: pyramid.levels, reduction: .minimum, by: reducing), label: "Viewport.DepthPyramid")
        return pyramid.texture
    }
}
