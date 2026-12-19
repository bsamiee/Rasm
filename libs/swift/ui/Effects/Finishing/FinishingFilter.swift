internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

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

    fileprivate var range: DepthRangeRecord {
        let sign: Float =
            switch direction {
            case .forward: 1
            case .reversed: -1
            }
        return DepthRangeRecord(discontinuity: discontinuity, clear: clearValue, direction: sign)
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

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DEPTH]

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
        let side = min(tile, max(width, height))
        let tiles = MTLSize(width: tilesCovering(width, side: side), height: tilesCovering(height, side: side), depth: 1)
        let motion = try session.resources(of: Self.self, for: (width, height, side), in: graph) { allocator throws(RenderingError) in
            (
                velocity: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.CameraVelocity"),
                maxima: try allocator.texture(width: tiles.width, height: tiles.height, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocityMaxima")
            )
        }
        let record = CameraBlurRecord(
            previous: previous.clipFromWorld, depth: depth.range, shutter: shutter, reach: min(maximumRadius, Float(max(width, height))) * 2, taps: UInt32(taps), tile: UInt32(side))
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
    internal enum Channels: UInt32, Sendable {
        case scalar = 1
        case color = 4
    }

    public let guide: (any MTLTexture)?
    public let radius: UInt16
    public let edgeTolerance: Float
    public let downsample: Int

    public init(radius: UInt16, edgeTolerance: Float, guide: (any MTLTexture)? = nil, downsample: Int = 4) throws(RenderingError) {
        try RenderingError.require(edgeTolerance > 0 && edgeTolerance * edgeTolerance > 0 && (edgeTolerance * edgeTolerance).isFinite && downsample > 0, .parameters)
        self.guide = guide
        self.radius = radius
        self.edgeTolerance = edgeTolerance
        self.downsample = downsample
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let guide = guide ?? source
        try destination.validateWrite(inputs: [source, guide], device: graph.commandQueue.device)
        try EffectLibrary.encode(passes(source, guide: guide, channels: .color, output: destination, session: session, in: graph), into: &graph)
    }

    internal func passes(
        _ source: any MTLTexture, guide: any MTLTexture, channels: Channels, output: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph
    ) throws(RenderingError) -> [Pass] {
        switch radius {
        case 0: return [EffectLibrary.pass("field_copy", textures: [output, source])]
        default:
            let width = tilesCovering(source.width, side: downsample)
            let rows = tilesCovering(source.height, side: downsample)
            let fields = try session.resources(of: Self.self, for: (width, rows, channels), in: graph) { allocator throws(RenderingError) in
                let height = rows * Int(channels.rawValue)
                return (
                    first: try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.GuideA"),
                    second: try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.GuideB")
                )
            }
            let reach = UInt32(tilesCovering(min(max(source.width, source.height), Int(radius)), side: downsample))
            let record = Pass.Argument.value(GuidedFilterRecord(reach: reach, channels: channels.rawValue, tolerance: edgeTolerance * edgeTolerance))
            return [
                EffectLibrary.pass(
                    "guided_moments", textures: [fields.first, source, guide === source ? nil : guide], buffers: [record], grid: .threads(MTLSize(width: width, height: rows, depth: 1))),
                EffectLibrary.pass("guided_box_rows", textures: [fields.second, fields.first], buffers: [record]),
                EffectLibrary.pass("guided_fit_columns", textures: [fields.first, fields.second], buffers: [record]),
                EffectLibrary.pass("guided_box_rows", textures: [fields.second, fields.first], buffers: [record]),
                EffectLibrary.pass("guided_box_columns", textures: [fields.first, fields.second], buffers: [record]),
                EffectLibrary.pass("guided_filter", textures: [output, guide, fields.first], buffers: [record])
            ]
        }
    }
}

public struct FinishingDetail: ComputeEffect {
    public let gains: [Float]
    private let edgeThreshold: Float
    private let shadows: Float
    private let highlights: Float

    public init(gains: [Float], edgeThreshold: Float, shadows: Float, highlights: Float) throws(RenderingError) {
        try RenderingError.require(
            !gains.isEmpty && gains.allSatisfy { gain in gain.isFinite && gain >= 0 } && [edgeThreshold, shadows, highlights].allSatisfy(\.isFinite) && edgeThreshold > 0, .parameters)
        self.gains = gains
        self.edgeThreshold = edgeThreshold
        self.shadows = simd_clamp(shadows, 0, 1)
        self.highlights = simd_clamp(highlights, 0, 1)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let pyramid = try PlatformImagePass.imagePyramid(source: source, levels: gains.count + 1, session: session, into: &graph, pixelFormat: .rgba32Float)
        let record = DetailToneRecord(edge: edgeThreshold, shadows: shadows, highlights: highlights, levels: UInt32(pyramid.mipmapLevelCount - 1))
        try EffectLibrary.encode([EffectLibrary.pass("detail_pyramid", textures: [destination, source, pyramid], buffers: [.value(record), .array(gains)])], into: &graph)
    }
}

public struct FinishingDehaze: ComputeEffect {
    public enum Haze: Sendable {
        case darkChannel(radius: UInt8)
        case depth(any MTLTexture, density: Float)
    }

    private struct Fields: Sendable {
        let haze: any MTLTexture
        let reduced: any MTLTexture
        let refined: any MTLTexture
    }

    public let haze: Haze
    public let air: SIMD3<Float>
    public let refinement: FinishingGuidedFilter
    private let strength: Float
    private let minimumTransmission: Float

    public init(haze: Haze, air: SIMD3<Float>, strength: Float, minimumTransmission: Float, refinement: FinishingGuidedFilter) throws(RenderingError) {
        let estimated =
            switch haze {
            case .darkChannel: true
            case .depth(_, let density): density.isFinite && density >= 0
            }
        try RenderingError.require(estimated && air.isFinite && air.min() > 0 && strength.isFinite && minimumTransmission > 0 && minimumTransmission <= 1, .parameters)
        self.haze = haze
        self.air = air
        self.refinement = refinement
        self.strength = simd_clamp(strength, 0, 1)
        self.minimumTransmission = minimumTransmission
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let (width, height) = (destination.width, destination.height)
        let fields = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            Fields(
                haze: try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Finishing.Haze"),
                reduced: try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Finishing.DarkReduced"),
                refined: try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Finishing.HazeRefined"))
        }
        let record = Pass.Argument.value(DehazeRecord(air: air, strength: strength, minimumTransmission: minimumTransmission))
        let estimate = try estimate(source, destination: destination, fields: fields, record: record, in: graph)
        let guide = refinement.guide ?? source
        try destination.validateWrite(inputs: [guide], device: graph.commandQueue.device)
        let refine = try refinement.passes(fields.haze, guide: guide, channels: .scalar, output: fields.refined, session: session, in: graph)
        try EffectLibrary.encode(estimate + refine + [EffectLibrary.pass("dehaze", textures: [destination, source, fields.refined], buffers: [record])], into: &graph)
    }

    private func estimate(_ source: any MTLTexture, destination: any MTLTexture, fields: Fields, record: Pass.Argument, in graph: borrowing PassGraph) throws(RenderingError) -> [Pass] {
        switch haze {
        case .depth(let depth, let density):
            try destination.validateWrite(inputs: [source, depth], device: graph.commandQueue.device)
            return [EffectLibrary.pass("depth_haze", textures: [fields.haze, depth], buffers: [.value(density)])]
        case .darkChannel(let radius):
            try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
            let reach = Int32(radius)
            let strides = Array(
                sequence(first: (reach: Int32(0), stride: min(reach, 1))) { window in
                    let covered = window.reach + window.stride
                    return covered < reach ? (covered, min(2 * covered + 1, reach - covered)) : nil
                }.map(\.stride))
            let targets = strides.indices.map { index in (strides.count - index).isMultiple(of: 2) ? fields.reduced : fields.haze }
            let first = EffectLibrary.pass("dark_channel", textures: [targets[0], source], buffers: [record, .value(strides[0])])
            return [first] + strides.indices.dropFirst().map { index in EffectLibrary.pass("dark_minimum", textures: [targets[index], targets[index - 1]], buffers: [.value(strides[index])]) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func tilesCovering(_ extent: Int, side: Int) -> Int { 1 + (extent - 1) / side }

extension SIMD3<Float> { internal var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite } }
