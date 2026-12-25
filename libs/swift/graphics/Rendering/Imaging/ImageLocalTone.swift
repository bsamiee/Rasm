public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageLocalTone: Sendable {
    public struct Haze: Sendable {
        public var strength: Float
        public var air: SIMD3<Float>?
        public var minimumTransmission: Float = 0.1
        public var airTolerance: Float = 0.25
        public var measurement = AirlightParameters(spread: 0.07, selectivity: 1, smoothness: 0.1, clipping: .infinity)

        public init(strength: Float, air: SIMD3<Float>? = nil) { (self.strength, self.air) = (strength, air) }
    }

    public var gains: [Float]
    public var contrast = SIMD2<Float>(1, 1)
    public var lift = SIMD2<Float>(0, 0)
    public var detail = SIMD2<Float>(1, 1)
    public var reach: Float = 2
    public var edge: Float = 1
    public var noise: Float = 0.02
    public var range: ClosedRange<Float> = -9...6
    public var pivot: Float = 0.18
    public var haze: Haze?
    public var luminance = PerceptualColor.rec709LuminanceWeightsFloat

    public init(gains: [Float] = [], haze: Haze? = nil) { (self.gains, self.haze) = (gains, haze) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        let short = min(source.width, source.height)
        let references = max(2, Int(((range.upperBound - range.lowerBound) / edge).rounded(.up)) + 1)
        try RenderingError.require(
            short >= 8 && edge > 0 && references <= 64 && reach > 0 && noise >= 0 && pivot > 0 && (gains + [edge, reach, noise, pivot]).allSatisfy(\.isFinite)
                && [contrast, lift, detail].allSatisfy { $0.x.isFinite && $0.y.isFinite } && (haze.map { $0.strength.isFinite && $0.minimumTransmission > 0 && $0.minimumTransmission <= 1 } ?? true),
            .parameters)
        let halvings = short.leadingZeroBitCount.distance(to: Int.bitWidth - 1)
        let levels = max(2, min(halvings - 1, max(gains.count - 1, 2 + halvings / 2)))
        let veil = min(max(1, halvings - 6), levels)
        let pairs = (references + 1) / 2
        let air = haze?.air ?? SIMD3(repeating: 1)
        let base = LocalToneParameters(
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), pivot: log2f(pivot), contrast: .init(x: contrast.x, y: contrast.y), lift: .init(x: lift.x, y: lift.y), reach: reach,
            detail: .init(x: detail.x, y: detail.y), edge: edge, noise: noise, firstReference: range.lowerBound, referenceSpacing: edge, references: UInt32(references), gain: 0, coarsest: 0,
            measuredAir: haze != nil && haze?.air == nil ? 1 : 0, veilLevel: UInt32(veil), veilPower: 4,
            haze: .init(
                air: .init(x: air.x, y: air.y, z: air.z), strength: haze?.strength ?? 0, minimumTransmission: haze?.minimumTransmission ?? 1, airTolerance: haze?.airTolerance ?? 0))
        func record(at level: Int) -> Pass.Argument {
            var record = base
            (record.gain, record.coarsest) = (gains.indices.contains(level) ? gains[level] : 0, level == levels ? 1 : 0)
            return .value(record)
        }
        let sizes = (1...levels).map { level in (width: 1 + (source.width - 1) >> level, height: 1 + (source.height - 1) >> level) }
        let fields = try sizes.map { size throws(RenderingError) in
            let layers = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false)
            (layers.textureType, layers.arrayLength, layers.storageMode, layers.usage) = (.type2DArray, 1 + pairs * (haze == nil ? 1 : 2), .private, [.shaderRead, .shaderWrite])
            return try target.device.texture(layers)
        }
        let changes = try sizes.map { size throws(RenderingError) in try ImageGPU.surface(target, width: size.width, height: size.height, format: .r16Float) }
        let sky = try ImageGPU.surface(target, width: 32, height: 32, format: .rgba16Float)
        let group = MTLSize(width: 32, height: 32, depth: 1)
        let measured =
            haze.map { haze in
                haze.air == nil
                    ? [
                        ImageGPU.kernel(
                            "airlight", into: sky, reading: [source], buffers: [.value(haze.measurement)],
                            grid: .threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: group))
                    ] : []
            } ?? []
        let reduced = (1..<levels).map { level in ImageGPU.kernel("local_tone_reduce", into: fields[level], reading: [fields[level - 1]], grid: .threads(sizes[level])) }
        let collapsed = (1...levels).reversed().map { level in
            let coarser = min(level, levels - 1)
            return ImageGPU.kernel(
                "local_tone_collapse", into: changes[level - 1], reading: [fields[level - 1], fields[coarser], level == levels ? source : changes[coarser]], buffers: [record(at: level)])
        }
        return measured + [ImageGPU.kernel("local_tone_fields", into: fields[0], reading: [source, sky], buffers: [record(at: 1)], grid: .threads(sizes[0]))] + reduced + collapsed
            + [ImageGPU.kernel("local_tone", into: target, reading: [source, fields[0], changes[0], fields[veil - 1], sky], buffers: [record(at: 0)])]
    }
}

public struct ImageGuidedFilter: Sendable {
    public let radius: Int
    public let tolerance: Float
    public let downsample: Int
    public let channels: UInt32

    public init(radius: Int, tolerance: Float, downsample: Int = 4, channels: UInt32 = 4) { (self.radius, self.tolerance, self.downsample, self.channels) = (radius, tolerance, downsample, channels) }

    public func passes(
        from source: any MTLTexture, guide: (any MTLTexture)? = nil, into target: any MTLTexture, luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat
    ) throws(RenderingError) -> [Pass] {
        let variance = tolerance * tolerance
        try RenderingError.require(radius > 0 && variance > 0 && variance.isFinite && downsample > 0 && (channels == 1 || channels == 4), .parameters)
        let (width, rows) = (1 + (source.width - 1) / downsample, 1 + (source.height - 1) / downsample)
        let weights = (x: luminance.x, y: luminance.y, z: luminance.z)
        let planes = (try ImageGPU.surface(source, width: width, height: rows * Int(channels)), try ImageGPU.surface(source, width: width, height: rows * Int(channels)))
        let reach = UInt32(1 + (min(max(source.width, source.height), radius) - 1) / downsample)
        func averaged(_ column: UInt32, _ tolerance: Float) -> Pass {
            ImageGPU.kernel(
                "guided_average", into: column == 0 ? planes.1 : planes.0, reading: [column == 0 ? planes.0 : planes.1],
                buffers: [.value(GuidedAverageParameters(radius: reach, rows: UInt32(rows), column: column, tolerance: tolerance)), ImageGPU.origin])
        }
        let moments = GuidedMomentsParameters(luminance: .init(x: weights.x, y: weights.y, z: weights.z), rows: UInt32(rows), channels: channels, externalGuide: guide == nil ? 0 : 1)
        let restored = GuidedReconstructionParameters(luminance: .init(x: weights.x, y: weights.y, z: weights.z), rows: UInt32(rows), channels: channels)
        return [
            ImageGPU.kernel(
                "guided_moments", into: planes.0, reading: [source, guide ?? source], buffers: [.value(moments), ImageGPU.origin], grid: .threads(MTLSize(width: width, height: rows, depth: 1))),
            averaged(0, 0), averaged(1, variance), averaged(0, 0), averaged(1, 0),
            ImageGPU.kernel("guided_reconstruction", into: target, reading: [guide ?? source, planes.0], buffers: [.value(restored), ImageGPU.origin])
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.Grid {
    fileprivate static func threads(_ size: (width: Int, height: Int)) -> Self { .threads(MTLSize(width: size.width, height: size.height, depth: 1)) }
}
