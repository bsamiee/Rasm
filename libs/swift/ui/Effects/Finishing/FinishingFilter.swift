internal import EffectsLayout
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DEPTH]

public struct FinishingDepth: Sendable {
    public enum Direction: Sendable {
        case forward
        case reversed
    }

    private enum Storage: Sendable {
        case native
        case sampled
    }

    public let texture: any MTLTexture
    public let direction: Direction
    public let clearValue: Float
    public let discontinuity: Float
    private let storage: Storage

    public init(texture: any MTLTexture, direction: Direction, clearValue: Float, discontinuity: Float) throws(RenderingError) {
        storage =
            switch texture.pixelFormat {
            case .depth16Unorm, .depth32Float, .depth32Float_stencil8: .native
            case .r16Float, .r16Unorm, .r32Float: .sampled
            default: throw .init(.unmet(.pixelFormat(texture.pixelFormat)))
            }
        self.texture = texture
        self.direction = direction
        self.clearValue = clearValue.isFinite ? simd_clamp(clearValue, 0, 1) : direction == .forward ? 1 : 0
        self.discontinuity = discontinuity.isFinite ? max(Float.ulpOfOne, discontinuity) : 0.01
    }

    fileprivate var range: DepthRangeParameters {
        let sign: Float =
            switch direction {
            case .forward: 1
            case .reversed: -1
            }
        return DepthRangeParameters(discontinuity: discontinuity, clearValue: clearValue, direction: sign)
    }

    fileprivate func kernel(_ name: String) -> String {
        switch storage {
        case .native: "native_\(name)"
        case .sampled: name
        }
    }
}

public struct FinishingLight: Sendable {
    public enum Emitter: Sendable {
        case directional(toward: SIMD3<Float>)
        case point(position: SIMD3<Float>, range: Float)
    }

    public let emitter: Emitter
    public let radiance: SIMD3<Float>
    public let angularRadius: Float
    public let shadowDistance: Float
    public let rim: Float

    public init(emitter: Emitter, radiance: SIMD3<Float>, angularRadius: Float = 0, shadowDistance: Float = 0, rim: Float = 0) throws(RenderingError) {
        let placed =
            switch emitter {
            case .directional(let toward): toward.isFinite && simd_length_squared(toward) > 0
            case .point(let position, let range): position.isFinite && range.isFinite && range > 0
            }
        try RenderingError.require(placed && radiance.isFinite && radiance.min() >= 0 && [angularRadius, shadowDistance, rim].allSatisfy(\.isFinite), .parameters)
        self.emitter = emitter
        self.radiance = radiance
        self.angularRadius = simd_clamp(angularRadius, 0, 1)
        self.shadowDistance = max(0, shadowDistance)
        self.rim = simd_clamp(rim, 0, 1)
    }

    fileprivate var record: RelightSourceRecord {
        let location =
            switch emitter {
            case .directional(let toward): SIMD4(toward, 0)
            case .point(let position, let range): SIMD4(position, range)
            }
        return RelightSourceRecord(location: location, radiance: radiance, angularRadius: angularRadius, shadowDistance: shadowDistance, rim: rim)
    }
}

public struct FinishingRelight: ComputeEffect {
    public let depth: FinishingDepth
    public let camera: ViewportCamera
    public let lights: [FinishingLight]
    public let normals: (any MTLTexture)?
    public let albedo: (any MTLTexture)?
    private let roughness: Float
    private let priorIllumination: Float
    private let shadowBias: Float

    public init(
        depth: FinishingDepth, camera: ViewportCamera, lights: [FinishingLight], roughness: Float, priorIllumination: Float, shadowBias: Float, normals: (any MTLTexture)? = nil,
        albedo: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        try RenderingError.require([roughness, priorIllumination, shadowBias].allSatisfy(\.isFinite) && priorIllumination > 0 && shadowBias >= 0, .parameters)
        try RenderingError.require(lights.count <= Int(relight_most_lights), .capacity(lights.count, limit: Int(relight_most_lights)))
        self.depth = depth
        self.camera = camera
        self.lights = lights
        self.normals = normals
        self.albedo = albedo
        self.roughness = simd_clamp(roughness, 0, 1)
        self.priorIllumination = priorIllumination
        self.shadowBias = shadowBias
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, depth.texture, normals, albedo].compactMap(\.self), device: graph.commandQueue.device)
        let record = RelightRecord(depth: depth.range, shadowBias: shadowBias, roughness: roughness, priorIllumination: priorIllumination, lights: UInt32(lights.count))
        let pass = EffectLibrary.pass(
            depth.kernel("depth_relight"), textures: [destination, source, depth.texture, normals, albedo],
            buffers: [.value(camera.uniforms), .value(record), .array(lights.isEmpty ? [RelightSourceRecord()] : lights.map(\.record))])
        try EffectLibrary.encode([pass], into: &graph)
    }
}

public struct FinishingMotionBlur: ComputeEffect {
    public let depth: FinishingDepth
    public let current: ViewportCamera
    public let previous: ViewportCamera
    public let taps: UInt8
    public let tile: Int
    private let shutter: Float
    private let maximumRadius: Float

    public init(depth: FinishingDepth, current: ViewportCamera, previous: ViewportCamera, shutterAngle: Angle, maximumRadius: Float, taps: UInt8, tile: Int = 8) throws(RenderingError) {
        try RenderingError.require(shutterAngle.radians.isFinite && maximumRadius.isFinite && maximumRadius >= 0 && taps > 0 && tile > 0, .parameters)
        self.depth = depth
        self.current = current
        self.previous = previous
        self.taps = taps
        self.tile = tile
        self.maximumRadius = maximumRadius
        shutter = Float(simd_clamp(shutterAngle.degrees / 360, 0, 1))
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let active = shutter > 0 && maximumRadius > 0 && taps > 1
        try destination.validateWrite(inputs: active ? [source, depth.texture] : [source], device: graph.commandQueue.device)
        let passes = try active ? motionPasses(source: source, destination: destination, session: session, graph: graph) : [EffectLibrary.pass("field_copy", textures: [destination, source])]
        try EffectLibrary.encode(passes, into: &graph)
    }

    private func motionPasses(source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, graph: borrowing PassGraph) throws(RenderingError) -> [Pass] {
        let (width, height) = (destination.width, destination.height)
        let side = min(tile, max(width, height), Int(metal_motion_most_tile))
        let tiles = MTLSize(width: tilesCovering(width, side: side), height: tilesCovering(height, side: side), depth: 1)
        let motion = try session.resources(of: Self.self, for: (width, height, side), in: graph) { allocator throws(RenderingError) in
            (
                velocity: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.CameraVelocity"),
                maxima: try allocator.texture(width: tiles.width, height: tiles.height, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocityMaxima")
            )
        }
        let exposure = ShutterParameters(exposure: shutter, interval: 1, opening: 0, closing: 0, phase: 0, readout: .init(x: 0, y: 0))
        let record = CameraBlurRecord(
            previous: previous.clipFromWorld, depth: depth.range,
            motion: MotionBlurParameters(shutter: exposure, reach: min(maximumRadius, Float(max(width, height))), taps: UInt32(taps), tile: UInt32(side), frame: 0))
        let maximum = try EffectLibrary.computePipeline(depth.kernel("camera_motion_maximum"), device: graph.commandQueue.device)
        let group = MTLSize(width: maximum.threadExecutionWidth, height: 1, depth: 1)
        return [
            EffectLibrary.pass(depth.kernel("camera_velocity"), textures: [motion.velocity, depth.texture], buffers: [.value(current.uniforms), .value(record)]),
            Pass(pipeline: maximum, bindings: Pass.bindings([motion.maxima, motion.velocity, depth.texture], buffers: [.value(record)]), grid: .threadgroups(tiles, threadsPerThreadgroup: group)),
            EffectLibrary.pass(depth.kernel("camera_motion_blur"), textures: [destination, source, motion.velocity, motion.maxima, depth.texture], buffers: [.value(record)])
        ]
    }
}

// --- [IMAGE_FILTERS]

public struct FinishingGuidedFilter: ComputeEffect {
    public let guide: (any MTLTexture)?
    public let radius: UInt16
    public let edgeTolerance: Float
    public let downsample: Int

    public init(radius: UInt16, edgeTolerance: Float, guide: (any MTLTexture)? = nil, downsample: Int = 4) throws(RenderingError) {
        try RenderingError.require(edgeTolerance > 0 && edgeTolerance * edgeTolerance > 0 && (edgeTolerance * edgeTolerance).isFinite && downsample > 0, .parameters)
        (self.guide, self.radius, self.edgeTolerance, self.downsample) = (guide, radius, edgeTolerance, downsample)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, guide].compactMap(\.self), device: graph.commandQueue.device)
        try EffectLibrary.encode(passes(source, guide: guide, channels: 4, output: destination), into: &graph)
    }

    fileprivate func passes(_ source: any MTLTexture, guide: (any MTLTexture)?, channels: UInt32, output: any MTLTexture) throws(RenderingError) -> [Pass] {
        radius == 0
            ? [EffectLibrary.pass("field_copy", textures: [output, source])]
            : try ImageGuidedFilter(radius: Int(radius), tolerance: edgeTolerance, downsample: downsample, channels: channels).passes(from: source, guide: guide, into: output)
    }
}

public struct FinishingLocalTone: ComputeEffect {
    public let settings: ImageLocalTone

    public init(_ settings: ImageLocalTone) { self.settings = settings }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        try EffectLibrary.encode(settings.passes(from: source, into: destination), into: &graph)
    }
}

public struct FinishingDepthHaze: ComputeEffect {
    public let depth: any MTLTexture
    public let density: Float
    public let haze: HazeParameters
    public let refinement: FinishingGuidedFilter

    public init(depth: any MTLTexture, density: Float, air: SIMD3<Float>, strength: Float, minimumTransmission: Float, airTolerance: Float = 0.25, refinement: FinishingGuidedFilter) throws(RenderingError) {
        try RenderingError.require(
            density.isFinite && density >= 0 && air.isFinite && air.min() > 0 && strength.isFinite && minimumTransmission > 0 && minimumTransmission <= 1 && airTolerance >= 0, .parameters)
        (self.depth, self.density, self.refinement) = (depth, density, refinement)
        haze = HazeParameters(air: .init(x: air.x, y: air.y, z: air.z), strength: strength, minimumTransmission: minimumTransmission, airTolerance: airTolerance)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let guide = refinement.guide ?? source
        try destination.validateWrite(inputs: [source, depth, guide], device: graph.commandQueue.device)
        let veils = try session.resources(of: Self.self, for: (destination.width, destination.height), in: graph) { allocator throws(RenderingError) in
            (
                measured: try allocator.texture(width: destination.width, height: destination.height, pixelFormat: .r16Float, label: "Finishing.Haze"),
                refined: try allocator.texture(width: destination.width, height: destination.height, pixelFormat: .r16Float, label: "Finishing.HazeRefined")
            )
        }
        func imaging(_ kernel: String, _ textures: [any MTLTexture], _ record: Pass.Argument) -> Pass {
            Pass(kernel, bindings: Pass.bindings(textures, buffers: [record]), library: .rendering)
        }
        let refined = try refinement.passes(veils.measured, guide: guide, channels: 1, output: veils.refined)
        try EffectLibrary.encode(
            [imaging("depth_haze", [veils.measured, depth, source], .value(DepthHazeParameters(air: haze.air, density: density)))] + refined
                + [imaging("remove_haze", [destination, source, veils.refined], .value(haze))], into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func tilesCovering(_ extent: Int, side: Int) -> Int { 1 + (extent - 1) / side }

extension SIMD3<Float> { internal var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite } }
