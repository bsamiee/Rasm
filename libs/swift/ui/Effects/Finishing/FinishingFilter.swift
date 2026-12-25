internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    // --- [DEPTH]

    @MemberwiseInit(.public) public struct Depth: Sendable {
        public enum Direction: Sendable {
            case forward
            case reversed
        }

        public var texture: any MTLTexture
        public var direction: Direction
        public var clearValue: Float? = nil
        public var discontinuity: Float = 0.01

        fileprivate var range: DepthRangeParameters {
            let clear = clearValue.flatMap { value in value.isFinite ? simd_clamp(value, 0, 1) : nil } ?? (direction == .forward ? 1 : 0)
            return DepthRangeParameters(
                discontinuity: discontinuity.isFinite ? max(Float.ulpOfOne, discontinuity) : 0.01, clearValue: clear, direction: direction == .forward ? 1 : -1)
        }

        fileprivate func kernel(_ name: String) throws(RenderingError) -> String {
            switch texture.pixelFormat {
            case .depth16Unorm, .depth32Float, .depth32Float_stencil8: "native_\(name)"
            case .r16Float, .r16Unorm, .r32Float: name
            default: throw .unmet(.pixelFormat(texture.pixelFormat))
            }
        }
    }

    @MemberwiseInit(.public) public struct Light: Equatable, Sendable {
        public enum Emitter: Equatable, Sendable {
            case directional(toward: SIMD3<Float>)
            case point(position: SIMD3<Float>, range: Float)
        }

        public var emitter: Emitter
        public var radiance: SIMD3<Float>
        public var angularRadius: Float = 0
        public var shadowDistance: Float = 0
        public var rim: Float = 0

        fileprivate func record() throws(RenderingError) -> RelightSourceRecord {
            let (location, isPlaced) =
                switch emitter {
                case .directional(let toward): (SIMD4(toward, 0), toward.isFinite && simd_length_squared(toward) > 0)
                case .point(let position, let range): (SIMD4(position, range), position.isFinite && range.isFinite && range > 0)
                }
            try RenderingError.require(isPlaced && radiance.isFinite && radiance.min() >= 0 && [angularRadius, shadowDistance, rim].allSatisfy(\.isFinite), .parameters)
            return RelightSourceRecord(
                location: location, radiance: radiance, angularRadius: simd_clamp(angularRadius, 0, 1), shadowDistance: max(0, shadowDistance), rim: simd_clamp(rim, 0, 1))
        }
    }

    @MemberwiseInit(.public) public struct Relight: ComputeEffect {
        public var depth: Depth
        public var camera: ViewportCamera
        public var lights: [Light]
        public var roughness: Float
        public var priorIllumination: Float
        public var shadowBias: Float
        public var normals: (any MTLTexture)? = nil
        public var albedo: (any MTLTexture)? = nil

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source, depth.texture, normals, albedo].compactMap(\.self))
            try RenderingError.require([roughness, priorIllumination, shadowBias].allSatisfy(\.isFinite) && priorIllumination > 0 && shadowBias >= 0, .parameters)
            let sources = try lights.map { light throws(RenderingError) in try light.record() }
            let record = RelightRecord(
                depth: depth.range, shadowBias: shadowBias, roughness: simd_clamp(roughness, 0, 1), priorIllumination: priorIllumination, lights: UInt32(sources.count))
            let pass = try EffectLibrary.pass(
                depth.kernel("depth_relight"), textures: [destination, source, depth.texture, normals, albedo],
                buffers: [.value(camera.uniforms), .value(record), .array(sources.isEmpty ? [RelightSourceRecord()] : sources)])
            try EffectLibrary.encode([pass], into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct MotionBlur: ComputeEffect {
        public var depth: Depth
        public var current: ViewportCamera
        public var previous: ViewportCamera
        public var shutterAngle: Angle
        public var maximumRadius: Float
        public var taps: UInt8
        public var tile: Int = 8

        private var shutter: Float { Float(simd_clamp(shutterAngle.degrees / 360, 0, 1)) }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(shutterAngle.radians.isFinite && maximumRadius.isFinite && maximumRadius >= 0 && taps > 0 && tile > 0, .parameters)
            let active = shutter > 0 && maximumRadius > 0 && taps > 1
            try destination.requireExtent(of: active ? [source, depth.texture] : [source])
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
            return try [
                EffectLibrary.pass(depth.kernel("camera_velocity"), textures: [motion.velocity, depth.texture], buffers: [.value(current.uniforms), .value(record)]),
                Pass(pipeline: maximum, bindings: Pass.bindings([motion.maxima, motion.velocity, depth.texture], buffers: [.value(record)]), grid: .threadgroups(tiles, threadsPerThreadgroup: group)),
                EffectLibrary.pass(depth.kernel("camera_motion_blur"), textures: [destination, source, motion.velocity, motion.maxima, depth.texture], buffers: [.value(record)])
            ]
        }
    }

    // --- [IMAGE_FILTERS]

    @MemberwiseInit(.public) public struct GuidedFilter: ComputeEffect {
        internal enum Channels: UInt32, Sendable {
            case scalar = 1
            case color = 4
        }

        public var radius: UInt16
        public var edgeTolerance: Float
        public var guide: (any MTLTexture)? = nil
        public var downsample: Int = 4

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let guide = guide ?? source
            try destination.requireExtent(of: [source, guide])
            try EffectLibrary.encode(passes(source, guide: guide, channels: .color, output: destination, session: session, in: graph), into: &graph)
        }

        internal func passes(
            _ source: any MTLTexture, guide: any MTLTexture, channels: Channels, output: any MTLTexture, session: ComputeEffectSession, in graph: borrowing PassGraph
        ) throws(RenderingError) -> [Pass] {
            let tolerance = edgeTolerance * edgeTolerance
            try RenderingError.require(edgeTolerance > 0 && tolerance > 0 && tolerance.isFinite && downsample > 0, .parameters)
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
                let record = Pass.Argument.value(GuidedFilterRecord(reach: reach, channels: channels.rawValue, tolerance: tolerance))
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

    @MemberwiseInit(.public) public struct Detail: ComputeEffect {
        public var gains: [Float]
        public var edgeThreshold: Float
        public var shadows: Float
        public var highlights: Float

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            try RenderingError.require(
                !gains.isEmpty && gains.allSatisfy { gain in gain.isFinite && gain >= 0 } && [edgeThreshold, shadows, highlights].allSatisfy(\.isFinite) && edgeThreshold > 0, .parameters)
            let pyramid = try PlatformImagePass.imagePyramid(source: source, levels: gains.count + 1, session: session, into: &graph, pixelFormat: .rgba32Float)
            let record = DetailToneRecord(edge: edgeThreshold, shadows: simd_clamp(shadows, 0, 1), highlights: simd_clamp(highlights, 0, 1), levels: UInt32(pyramid.mipmapLevelCount - 1))
            try EffectLibrary.encode([EffectLibrary.pass("detail_pyramid", textures: [destination, source, pyramid], buffers: [.value(record), .array(gains)])], into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct Dehaze: ComputeEffect {
        public enum Haze: Sendable {
            case darkChannel(radius: UInt8)
            case depth(any MTLTexture, density: Float)
        }

        private struct Fields: Sendable {
            let haze: any MTLTexture
            let reduced: any MTLTexture
            let refined: any MTLTexture
        }

        public var haze: Haze
        public var air: SIMD3<Float>
        public var strength: Float
        public var minimumTransmission: Float
        public var refinement: GuidedFilter

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let isMeasured =
                switch haze {
                case .darkChannel: true
                case .depth(_, let density): density.isFinite && density >= 0
                }
            try RenderingError.require(isMeasured && air.isFinite && air.min() > 0 && strength.isFinite && minimumTransmission > 0 && minimumTransmission <= 1, .parameters)
            let (width, height) = (destination.width, destination.height)
            let fields = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                Fields(
                    haze: try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Finishing.Haze"),
                    reduced: try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Finishing.DarkReduced"),
                    refined: try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Finishing.HazeRefined"))
            }
            let record = Pass.Argument.value(DehazeRecord(air: air, strength: simd_clamp(strength, 0, 1), minimumTransmission: minimumTransmission))
            let estimate = try estimate(source, destination: destination, fields: fields, record: record)
            let guide = refinement.guide ?? source
            try destination.requireExtent(of: [guide])
            let refine = try refinement.passes(fields.haze, guide: guide, channels: .scalar, output: fields.refined, session: session, in: graph)
            try EffectLibrary.encode(estimate + refine + [EffectLibrary.pass("dehaze", textures: [destination, source, fields.refined], buffers: [record])], into: &graph)
        }

        private func estimate(_ source: any MTLTexture, destination: any MTLTexture, fields: Fields, record: Pass.Argument) throws(RenderingError) -> [Pass] {
            switch haze {
            case .depth(let depth, let density):
                try destination.requireExtent(of: [source, depth])
                return [EffectLibrary.pass("depth_haze", textures: [fields.haze, depth], buffers: [.value(density)])]
            case .darkChannel(let radius):
                try destination.requireExtent(of: [source])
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func tilesCovering(_ extent: Int, side: Int) -> Int { 1 + (extent - 1) / side }

extension SIMD3<Float> { internal var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite } }
