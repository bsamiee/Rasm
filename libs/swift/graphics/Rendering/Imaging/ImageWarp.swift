public import ImagingLayout
public import ShadingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageWarp: Sendable {
    public enum Displacement: Sendable {
        case twirl(TwirlParameters), bulge(BulgeParameters), wave(WaveParameters), turbulence(TurbulenceParameters), kaleidoscope(KaleidoscopeParameters)

        fileprivate var payload: (DisplacementKind, ImageRecord) {
            switch self {
            case .twirl(let record): (.twirl, ImageRecord(record))
            case .bulge(let record): (.bulge, ImageRecord(record))
            case .wave(let record): (.wave, ImageRecord(record))
            case .turbulence(let record): (.turbulence, ImageRecord(record))
            case .kaleidoscope(let record): (.kaleidoscope, ImageRecord(record))
            }
        }
    }

    public enum Coordinates: Sendable {
        case identity
        case image(any MTLTexture)
        case offsets(any MTLTexture, gain: PackedFloat4x4)
        case gradient(height: any MTLTexture, offsets: (any MTLTexture)? = nil, gain: PackedFloat3x2)
        case planar(PackedFloat4x4)
        case reprojection(output: ProjectionParameters, input: ProjectionParameters, rotation: SIMD4<Float>, outputWindow: (any MTLTexture)? = nil, inputWindow: (any MTLTexture)? = nil)
        case displacement(center: SIMD2<Float>, Displacement)
        case polar(center: SIMD2<Float>, inverse: Bool)
        case shake(time: Float, pose: PoseShakeParameters, motion: PackedFloat3x2, placement: PackedFloat3x2)
    }

    public struct Map: Sendable {
        public var coordinates: Coordinates
        public var sampling: TextureSampling
        public var across: TextureWrapMode
        public var down: TextureWrapMode
        public var reach: Int32

        public init(_ coordinates: Coordinates, sampling: TextureSampling = .linear, across: TextureWrapMode = .clamp, down: TextureWrapMode = .clamp, reach: Int32 = 3) {
            self.coordinates = coordinates
            self.sampling = sampling
            self.across = across
            self.down = down
            self.reach = reach
        }

        fileprivate func encode() throws(MetalPipelineError) -> ImageRecord {
            try PassGraph.require(reach > 0, subject: "Image warp", message: "Sampling reach must be positive")
            let map = { (kind: CoordinateMapKind) in CoordinateMapParameters(kind: kind, sampling: sampling, across: across, down: down, reach: reach) }
            switch coordinates {
            case .identity: return ImageRecord(map(.composed))
            case .image(let coordinates): return ImageRecord(STMapInputParameters(map: map(.stMap), coordinates: .init()), attaching: [(\.coordinates, coordinates)])
            case .offsets(let plane, let gain): return ImageRecord(OffsetMapParameters(map: map(.offsets), plane: .init(), gain: gain), attaching: [(\.plane, plane)])
            case .gradient(let height, let plane, let gain):
                return ImageRecord(GradientMapParameters(map: map(.gradient), height: .init(), gain: gain, plane: .init()), attaching: [(\.height, height), (\.plane, plane)])
            case .planar(let homography): return ImageRecord(PlanarMapParameters(map: map(.planar), homography: homography))
            case .reprojection(let output, let input, let rotation, let outputWindow, let inputWindow):
                try PassGraph.require(
                    (output.kind != .fitted || outputWindow != nil) && (input.kind != .fitted || inputWindow != nil), subject: "Reprojection",
                    message: "Fitted projections require their sampled lens edges")
                return ImageRecord(
                    ReprojectionMapParameters(map: map(.reprojection), output: output, input: input, turn: rotation, outputWindow: .init(), inputWindow: .init()),
                    attaching: [(\.outputWindow, outputWindow), (\.inputWindow, inputWindow)])
            case .displacement(let center, let displacement):
                let (kind, payload) = displacement.payload
                return ImageRecord(DisplacementMapParameters(map: map(.displacement), center: center, field: kind), followedBy: [payload])
            case .polar(let center, let inverse): return ImageRecord(PolarMapParameters(map: map(.polar), inverse: inverse ? 1 : 0, center: center))
            case .shake(let time, let pose, let motion, let placement): return ImageRecord(ShakeMapParameters(map: map(.shaken), shake: pose, time: time, motion: motion, placed: placement))
            }
        }
    }

    public struct Sample: Sendable {
        public var maps: [Map]
        public var gains: SIMD4<Float>

        public init(_ maps: [Map], gains: SIMD4<Float> = .one) {
            self.maps = maps
            self.gains = gains
        }
    }

    public let samples: [Sample]

    public init(_ samples: [Sample]) { self.samples = samples }
    public init(_ maps: [Map]) { samples = [Sample(maps)] }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try PassGraph.require(!samples.isEmpty && UInt32(exactly: samples.count) != nil, subject: "Image warp", message: "Provide mapped samples with a count that fits in UInt32")
        let encoded = try samples.map { sample throws(MetalPipelineError) in
            try PassGraph.require(
                !sample.maps.isEmpty && (0..<4).allSatisfy { sample.gains[$0].isFinite }, subject: "Image warp", message: "Each sample needs at least one map and finite channel gains")
            let maps = try sample.maps.map { map throws(MetalPipelineError) in try map.encode() }
            return ImageRecord(WarpSampleParameters(gains: sample.gains), followedBy: maps)
        }
        let record = ImageRecord(WarpParameters(samples: UInt32(samples.count)), prefixed: false, followedBy: encoded)
        try ImageGPU.requireDisjoint([source] + record.reads, from: target, "Image warp")
        let buffer = try ImageGPU.buffer(record.bytes, on: target.device)
        return ImageGPU.kernel("warped", into: target, reading: [source], buffers: [.buffer(buffer), ImageGPU.origin], indirectReads: record.reads)
    }

    public static func coordinateMap(_ maps: [Map], source: SIMD2<UInt32>, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try PassGraph.require(
            !maps.isEmpty && source.x > 0 && source.y > 0 && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), subject: "Coordinate map",
            message: "Provide ordered maps, the source extent, and a four-channel floating-point destination")
        let encoded = try maps.map { map throws(MetalPipelineError) in try map.encode() }
        let header = ImageRecord(followedBy: encoded)
        let record = ImageRecord(STMapParameters(width: source.x, height: source.y), prefixed: false, followedBy: [header])
        try ImageGPU.requireDisjoint(record.reads, from: target, "Coordinate map")
        let buffer = try ImageGPU.buffer(record.bytes, on: target.device)
        return ImageGPU.kernel("st_map", into: target, buffers: [.buffer(buffer), ImageGPU.origin], indirectReads: record.reads)
    }

    public static func fittedEdges(of lens: ProjectionParameters, on device: any MTLDevice) throws(MetalPipelineError) -> (texture: any MTLTexture, pass: Pass) {
        let edges = try ImageGPU.texture(on: device, width: Int(max(lens.width, lens.height)) + 1, height: 4, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        return (edges, ImageGPU.kernel("fitted_edges", into: edges, buffers: [.value(FittedProjectionEdges(lens: lens))]))
    }
}
