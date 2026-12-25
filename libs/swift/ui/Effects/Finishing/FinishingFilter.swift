internal import EffectsLayout
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    // --- [DEPTH]

    @MemberwiseInit(.public) public struct Depth: Sendable {
        public var texture: any MTLTexture
        public var coding: DepthCoding? = nil
        public var discontinuity: Float = 0.01

        fileprivate var gap: Float { discontinuity.isFinite ? max(Float.ulpOfOne, discontinuity) : 0.01 }

        fileprivate func view(from camera: ViewportCamera) throws(RenderingError) -> DepthView {
            var view = try camera.view(width: texture.width, height: texture.height)
            view.depth = coding ?? view.depth
            return view
        }

        fileprivate func pass(_ kernel: String, textures: [(any MTLTexture)?], buffers: [Pass.Argument], grid: Pass.Grid? = nil) throws(RenderingError) -> Pass {
            let isBuffer: Bool =
                switch texture.pixelFormat {
                case .depth16Unorm, .depth32Float, .depth32Float_stencil8: true
                case .r16Float, .r16Unorm, .r32Float: false
                default: throw .unmet(.pixelFormat(texture.pixelFormat))
                }
            let constants: FunctionConstants = [
                Int(reprojection_constant_depth_buffer): .uint32(isBuffer ? 1 : 0), Int(reprojection_constant_depth_picture): .uint32(isBuffer ? 0 : 1)
            ]
            return Pass(kernel, bindings: Pass.bindings(textures, buffers: buffers), library: .rendering, constants: constants, grid: grid)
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

        fileprivate func record() throws(RenderingError) -> RelightLampParameters {
            let (place, range, isPlaced) =
                switch emitter {
                case .directional(let toward): (toward, Float(0), toward.isFinite && simd_length_squared(toward) > 0)
                case .point(let position, let range): (position, range, position.isFinite && range.isFinite && range > 0)
                }
            try RenderingError.require(isPlaced && radiance.isFinite && radiance.min() >= 0 && [angularRadius, shadowDistance, rim].allSatisfy(\.isFinite), .parameters)
            return RelightLampParameters(
                place: .init(x: place.x, y: place.y, z: place.z), range: range, radiance: .init(x: radiance.x, y: radiance.y, z: radiance.z), angularRadius: simd_clamp(angularRadius, 0, 1),
                shadowDistance: max(0, shadowDistance), rim: simd_clamp(rim, 0, 1))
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
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source, depth.texture, normals, albedo].compactMap(\.self))
            try RenderingError.require([roughness, priorIllumination, shadowBias].allSatisfy(\.isFinite) && priorIllumination > 0 && shadowBias >= 0, .parameters)
            try RenderingError.require(lights.count <= Int(relight_most_lights), .capacity(lights.count, limit: Int(relight_most_lights)))
            let lamps = try lights.map { light throws(RenderingError) in try light.record() }
            let record = try DepthRelightParameters(
                view: depth.view(from: camera), discontinuity: depth.gap, shadowBias: shadowBias, roughness: simd_clamp(roughness, 0, 1), priorIllumination: priorIllumination,
                lights: UInt32(lamps.count), hasNormals: normals == nil ? 0 : 1, hasAlbedo: albedo == nil ? 0 : 1)
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                [
                    try depth.pass(
                        "depth_relight", textures: [output, input, depth.texture, normals, albedo],
                        buffers: [.value(record), .array(lamps.isEmpty ? [RelightLampParameters()] : lamps)])
                ]
            }
        }
    }

    @MemberwiseInit(.public) public struct MotionBlur: ComputeEffect {
        private static let mostTile = 64

        public var depth: Depth
        public var current: ViewportCamera
        public var previous: ViewportCamera
        public var shutterAngle: Angle
        public var maximumRadius: Float
        public var taps: UInt8
        public var tile: Int = 8
        public var opening: Float = 0
        public var closing: Float = 0
        public var phase: Float = 0
        public var readout: SIMD2<Float> = .zero
        public var frame: UInt32 = 0

        private var shutter: Float { Float(simd_clamp(shutterAngle.degrees / 360, 0, 1)) }

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(
                shutterAngle.radians.isFinite && maximumRadius.isFinite && maximumRadius >= 0 && taps > 0 && 1...Self.mostTile ~= tile
                    && [opening, closing, phase, readout.x, readout.y].allSatisfy(\.isFinite), .parameters)
            switch shutter > 0 && maximumRadius > 0 && taps > 1 {
            case false: try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            case true:
                try destination.requireExtent(of: [source, depth.texture])
                try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) {
                    input, output, graph throws(RenderingError) in try passes(source: input, destination: output, session: session, graph: graph)
                }
            }
        }

        private func passes(source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, graph: borrowing PassGraph) throws(RenderingError) -> [Pass] {
            let (width, height) = (source.width, source.height)
            let side = min(tile, max(width, height))
            let tiles = MTLSize(width: tilesCovering(width, side: side), height: tilesCovering(height, side: side), depth: 1)
            let motion = try session.resources(of: Self.self, for: ("motion", width, height, side), in: graph) { allocator throws(RenderingError) in
                (
                    velocity: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Finishing.CameraVelocity"),
                    maxima: try allocator.texture(width: tiles.width, height: tiles.height, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocityMaxima")
                )
            }
            let (now, before) = (try depth.view(from: current), try depth.view(from: previous))
            let velocity = CameraVelocityParameters(current: now, previous: before.camera)
            let blur = CameraBlurParameters(
                depth: now.depth, discontinuity: depth.gap,
                motion: MotionBlurParameters(
                    shutter: ShutterParameters(exposure: shutter, interval: 1, opening: max(0, opening), closing: max(0, closing), phase: phase, readout: readout),
                    reach: min(maximumRadius, Float(max(width, height))), taps: UInt32(taps), tile: UInt32(side), frame: frame))
            let group = MTLSize(width: Int(reprojection_tile_lanes), height: 1, depth: 1)
            return try [
                depth.pass("camera_velocity", textures: [motion.velocity, depth.texture], buffers: [.value(velocity)]),
                depth.pass(
                    "camera_motion_maximum", textures: [motion.maxima, motion.velocity, depth.texture], buffers: [.value(blur)], grid: .threadgroups(tiles, threadsPerThreadgroup: group)),
                depth.pass("camera_motion_blur", textures: [destination, source, motion.velocity, motion.maxima, depth.texture], buffers: [.value(blur)])
            ]
        }
    }

    // --- [IMAGE_FILTERS]

    @MemberwiseInit(.public) public struct GuidedFilter: ComputeEffect {
        public var radius: UInt16
        public var edgeTolerance: Float
        public var guide: (any MTLTexture)? = nil
        public var downsample: Int = 4

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source, guide].compactMap(\.self))
            switch radius {
            case 0: try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            default:
                let smoothing = ImageGuidedFilter(radius: Int(radius), tolerance: edgeTolerance, downsample: downsample)
                try EffectLibrary.filter(Self.self, source: source, image: guide, destination: destination, context: context, session: session, into: &graph) {
                    input, output, _ throws(RenderingError) in try smoothing.passes(from: input, guide: guide, into: output)
                }
            }
        }
    }

    @MemberwiseInit(.public) public struct Detail: ComputeEffect {
        public var gains: [Float]
        public var edgeThreshold: Float
        public var shadows: Float
        public var highlights: Float
        public var contrast: SIMD2<Float> = .one
        public var lift: SIMD2<Float> = .zero
        public var noise: Float = 0.02

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(!gains.isEmpty && [edgeThreshold, shadows, highlights].allSatisfy(\.isFinite) && edgeThreshold > 0, .parameters)
            var tone = ImageLocalTone(gains: gains.map { gain in gain - 1 })
            (tone.edge, tone.contrast, tone.lift, tone.noise) = (edgeThreshold, contrast, lift, noise)
            tone.detail = SIMD2(1 - simd_clamp(shadows, 0, 1), 1 - simd_clamp(highlights, 0, 1))
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try tone.passes(from: input, into: output)
            }
        }
    }

    @MemberwiseInit(.public) public struct Dehaze: ComputeEffect {
        public enum Haze: Sendable {
            case measured
            case depth(any MTLTexture, density: Float)
        }

        public var haze: Haze = .measured
        public var air: SIMD3<Float>? = nil
        public var strength: Float
        public var minimumTransmission: Float = 0.1
        public var refinement: GuidedFilter? = nil

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let share: (any MTLTexture)? =
                switch haze {
                case .measured: nil
                case .depth(let distances, let density):
                    try { () throws(RenderingError) in
                        try destination.requireExtent(of: [distances])
                        try RenderingError.require(density.isFinite && density >= 0, .parameters)
                        return try session.resources(of: DepthVeilParameters.self, for: (distances.width, distances.height), in: graph) { allocator throws(RenderingError) in
                            try allocator.texture(width: distances.width, height: distances.height, pixelFormat: .r16Float, label: "Finishing.Veil")
                        }
                    }()
                }
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, graph throws(RenderingError) in
                switch (haze, share) {
                case (.depth(let distances, let density), let share?):
                    let measured = Pass("depth_veil", bindings: Pass.bindings([share, distances], buffers: [.value(DepthVeilParameters(density: density))]), library: .rendering)
                    let refined = try refinement.map { filter throws(RenderingError) in
                        let veil = try session.resources(of: GuidedFilter.self, for: (share.width, share.height), in: graph) { allocator throws(RenderingError) in
                            try allocator.texture(width: share.width, height: share.height, pixelFormat: .r16Float, label: "Finishing.VeilRefined")
                        }
                        let smoothing = ImageGuidedFilter(radius: Int(max(1, filter.radius)), tolerance: filter.edgeTolerance, downsample: filter.downsample, channels: 1)
                        return (veil: veil, passes: try smoothing.passes(from: share, guide: filter.guide ?? input, into: veil))
                    }
                    return try [measured] + (refined?.passes ?? []) + tone(veiledBy: .given(refined?.veil ?? share)).passes(from: input, into: output)
                case (.depth, nil), (.measured, _): return try tone(veiledBy: .measured).passes(from: input, into: output)
                }
            }
        }

        private func tone(veiledBy veil: ImageLocalTone.Haze.Veil) -> ImageLocalTone {
            var haze = ImageLocalTone.Haze(strength: simd_clamp(strength, 0, 1), air: air, veil: veil)
            haze.minimumTransmission = minimumTransmission
            return ImageLocalTone(haze: haze)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func tilesCovering(_ extent: Int, side: Int) -> Int { 1 + (extent - 1) / side }

extension SIMD3<Float> { internal var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite } }
