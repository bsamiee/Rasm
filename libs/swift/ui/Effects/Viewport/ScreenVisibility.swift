public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OCCLUSION] -----------------------------------------------------------------------

extension AmbientOcclusion: CameraRecord {
    public static let function = "viewport_ambient_occlusion"

    public static let standard = Self(camera: .init(), radius: 0.6, thickness: 0.15, strength: 1.2, filterDistance: 0.4, filterSharpness: 8, slices: 2, steps: 6, filterStride: 2, sequence: 0)

    public func passes(_ surface: ViewportSurfaces, camera: ViewportCamera, through intermediate: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let record = seen(from: camera)
        return [
            try record.pass(into: intermediate, reading: surface.textures),
            try record.pass("viewport_occlusion_filter", into: target, reading: [intermediate] + surface.textures)
        ]
    }
}

extension ContactShadow: CameraRecord {
    public static let function = "viewport_contact_shadow"

    public static let standard = Self(camera: .init(), light: SIMD3(0.4, 0.7, 0.5), depthFade: SIMD2(0.15, 0.6), length: 0.8, thickness: 0.12, normalBias: 0.01, fadeFrom: 0.7, steps: 12, sequence: 0)

    public func pass(_ surface: ViewportSurfaces, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(light)
        return try seen(from: camera).with { $0.light = direction }.pass(into: target, reading: surface.textures)
    }
}

// --- [DEPTH_CUES] ----------------------------------------------------------------------

extension CavityShade: CameraRecord {
    public static let function = "viewport_cavity_shade"

    public static let standard = Self(camera: .init(), ridgeGain: 0.6, valleyGain: 0.8, maximumDepth: 0.5, stride: 1)

    public func pass(_ surface: ViewportSurfaces, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera).pass(into: target, reading: surface.textures + [color])
    }
}

extension EyeDomeShade: CameraRecord {
    public static let function = "viewport_eye_dome_shade"

    public static let standard = Self(camera: .init(), strength: 1.4, longRangeInfluence: 0.45, shortRadius: 2, longRadius: 8)

    public func pass(positions: any MTLTexture, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera).pass(into: target, reading: [positions, color])
    }
}

extension OccludedGhost: CameraRecord {
    public static let function = "viewport_occluded_ghost"

    public static let standard = Self(camera: .init(), tint: SIMD4(0.2, 0.75, 1, 0.85), relativeDepthBias: 0.02, spacing: 6, dotRadius: 0.35, outlineWidth: 2)

    public func pass(of selected: any MTLTexture, behind scene: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera).pass(into: target, reading: [scene, selected])
    }
}

// --- [REFLECTION] ----------------------------------------------------------------------

extension GroundReflection: CameraRecord {
    public static let function = "viewport_ground_reflection"

    public static let standard = Self(
        camera: .init(), plane: .init(), environment: SIMD4(0.15, 0.2, 0.28, 1), maximumDistance: 12, thickness: 0.25, reflectance: 0.04, planeTolerance: 0.01, normalBias: 0.02, roughness: 0.15,
        edgeFade: 0.12, normalAlignment: 0.75, distanceFadeStart: 0.75, steps: 32)

    public func pass(
        _ surface: ViewportSurfaces, on ground: ViewportPlane, depth: any MTLTexture, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try seen(from: camera).with { $0.plane = ground.uniforms }.pass(into: target, reading: surface.textures + [depth], tables: [color])
    }
}

// --- [HISTORY] -------------------------------------------------------------------------

extension ViewCameraRecord: ViewportRecord { public static let function = "viewport_depth_base" }
extension ViewHistoryRecord: ViewportRecord { public static let function = "viewport_history_resolve" }
extension ViewMotionRecord: ViewportRecord { public static let function = "viewport_motion" }

@MemberwiseInit(.public) public struct AccumulatedView: Sendable {
    public let color: any MTLTexture
    public let positions: any MTLTexture
    @Init(default: 1) public let samples: UInt32

    public func adding(color: any MTLTexture, positions: any MTLTexture, disocclusionDistance: Float, into target: any MTLTexture) throws(RenderingError) -> (next: Self, pass: Pass) {
        try RenderingError.require(self.color.pixelFormat == .rgba32Float, .pixelFormat(self.color.pixelFormat))
        try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(target.pixelFormat))
        let record = ViewHistoryRecord(disocclusionDistance: max(1e-6, disocclusionDistance), weight: 1 / (1 + Float(samples)))
        let pass = try record.pass(into: target, reading: [color, positions, self.color, self.positions])
        return (Self(color: target, positions: positions, samples: samples &+ 1), pass)
    }
}

extension TemporalUpscaler {
    public func passes(
        color: any MTLTexture, positions: any MTLTexture, camera: ViewportCamera, after previous: (camera: ViewportCamera, time: Double)?, at time: Double, jitter: SIMD2<Float> = .zero,
        into target: any MTLTexture, in graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        func plane(_ format: MTLPixelFormat, _ label: String) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: color.width, height: color.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            return try graph.texture(descriptor, label: label)
        }
        let motion = try plane(.rg16Float, "Viewport.Motion")
        let depth = try plane(.r32Float, "Viewport.Depth")
        let record = ViewMotionRecord(current: camera.clipFromWorld, previous: (previous?.camera ?? camera).clipFromWorld)
        let frame = Frame(color: color, depth: depth, motion: motion, into: target, at: time, previousTime: previous?.time, jitter: jitter)
        return [try record.pass(into: motion, reading: [], tables: [depth], masks: [positions]), .upscale(frame, using: self)]
    }
}

// --- [DEPTH_PYRAMID] -------------------------------------------------------------------

extension ViewportCamera {
    public func depthPyramid(of positions: any MTLTexture, session: ComputeEffectSession, in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let pyramid = try session.pyramid(of: ViewCameraRecord.self, width: positions.width, height: positions.height, pixelFormat: .r32Float, in: graph)
        let passes = try pyramid.passes(reducing: .minimum) { base throws(RenderingError) in try uniforms.pass(into: base, reading: [positions]) }
        try graph.encode(passes, label: "Viewport.DepthPyramid")
        return pyramid.texture
    }
}
