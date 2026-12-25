public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageLocalTone: Sendable {
    public struct Haze: Sendable {
        public enum Veil: Sendable {
            case measured
            case given(any MTLTexture)
            case depth(any MTLTexture, density: Float)
        }

        public var strength: Float
        public var air: SIMD3<Float>?
        public var veil: Veil
        public var minimumTransmission: Float = 0.1
        public var airTolerance: Float = 0.25
        public var measurement = AirlightParameters(spread: 0.07, selectivity: 1, smoothness: 0.1, clipping: .infinity)

        public init(strength: Float, air: SIMD3<Float>? = nil, veil: Veil = .measured) { (self.strength, self.air, self.veil) = (strength, air, veil) }

        fileprivate var isMeasured: Bool {
            switch veil {
            case .measured: true
            case .given, .depth: false
            }
        }

        fileprivate func shares(like target: any MTLTexture) throws(RenderingError) -> (texture: (any MTLTexture)?, passes: [Pass]) {
            switch veil {
            case .measured: return (nil, [])
            case .given(let share):
                try ImageGPU.match([share], target)
                return (share, [])
            case .depth(let distances, let density):
                try ImageGPU.match([distances], target)
                try RenderingError.require(density.isFinite && density >= 0, .parameters)
                let share = try ImageGPU.surface(target, format: .r16Float)
                return (share, [ImageGPU.kernel("depth_veil", into: share, reading: [distances], buffers: [.value(DepthVeilParameters(density: density))])])
            }
        }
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
    public var luminance = Gamut.sRGB.luminanceWeights

    public init(gains: [Float] = [], haze: Haze? = nil) { (self.gains, self.haze) = (gains, haze) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        let short = min(source.width, source.height)
        let references = max(2, Int(((range.upperBound - range.lowerBound) / edge).rounded(.up)) + 1)
        try RenderingError.require(
            short >= 8 && edge > 0 && references <= Int(local_tone_references) && reach > 0 && noise >= 0 && pivot > 0 && (gains + [edge, reach, noise, pivot]).allSatisfy(\.isFinite)
                && [contrast, lift, detail].allSatisfy { $0.x.isFinite && $0.y.isFinite } && (haze.map { $0.strength.isFinite && $0.minimumTransmission > 0 && $0.minimumTransmission <= 1 } ?? true),
            .parameters)
        let shaped = !gains.allSatisfy { $0 == 0 } || contrast != SIMD2(repeating: 1) || lift != .zero
        let measured = haze.map(\.isMeasured) ?? false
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
        let fields = try sizes.map { size throws(RenderingError) in try target.layers(1 + pairs * (measured ? 2 : 1), width: size.width, height: size.height, format: .rgba16Float) }
        let changes = try sizes.map { size throws(RenderingError) in try ImageGPU.surface(target, width: size.width, height: size.height, format: .r16Float) }
        let sky = try ImageGPU.surface(target, width: 32, height: 32, format: .rgba16Float)
        let breathed = [haze].compactMap(\.self).filter { $0.air == nil }.map { haze in
            ImageGPU.kernel(
                "airlight", into: sky, reading: [source], buffers: [.value(haze.measurement)],
                grid: .threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: sky.width, height: sky.height, depth: 1)))
        }
        let veiled: (texture: (any MTLTexture)?, passes: [Pass]) = try haze.map { haze throws(RenderingError) in try haze.shares(like: target) } ?? (texture: nil, passes: [])
        let reduced = (1..<levels).map { level in ImageGPU.kernel("local_tone_reduce", into: fields[level], reading: [fields[level - 1]]) }
        let collapsed = (1...levels).reversed().map { level in
            let coarser = min(level, levels - 1)
            return ImageGPU.kernel(
                "local_tone_collapse", into: changes[level - 1], reading: [fields[level - 1], fields[coarser], level == levels ? source : changes[coarser]], buffers: [record(at: level)])
        }
        let pyramid: [Pass] =
            shaped || measured ? [ImageGPU.kernel("local_tone_fields", into: fields[0], reading: [source, sky], buffers: [record(at: 1)], grid: .threads(sizes[0]))] + reduced : []
        let slots: [(any MTLTexture)?] = [target, source, shaped ? fields[0] : nil, shaped ? changes[0] : nil, measured ? fields[veil - 1] : nil, sky, veiled.texture]
        let toned = Pass("local_tone", bindings: Pass.bindings(slots, buffers: [record(at: 0)]), library: .rendering)
        let stages: [[Pass]] = [breathed, veiled.passes, pyramid, shaped ? collapsed : [], [toned]]
        return stages.flatMap(\.self)
    }
}

public struct ImageGuidedFilter: Sendable {
    public let radius: Int
    public let tolerance: Float
    public let downsample: Int
    public let channels: UInt32

    public init(radius: Int, tolerance: Float, downsample: Int = 4, channels: UInt32 = 4) { (self.radius, self.tolerance, self.downsample, self.channels) = (radius, tolerance, downsample, channels) }

    public func passes(
        from source: any MTLTexture, guide: (any MTLTexture)? = nil, into target: any MTLTexture, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    ) throws(RenderingError) -> [Pass] {
        let variance = tolerance * tolerance
        try RenderingError.require(radius > 0 && variance > 0 && variance.isFinite && downsample > 0 && (channels == 1 || channels == 4), .parameters)
        let grid = (width: 1 + (target.width - 1) / downsample, height: 1 + (target.height - 1) / downsample)
        let reach = UInt32(1 + (min(max(target.width, target.height), radius) - 1) / downsample)
        let light = Pass.Argument.value(GuideLightParameters(luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), external: guide == nil ? 0 : 1))
        let pairs = try (channels == 1 ? [1, 1] : [3, 2]).map { layers throws(RenderingError) in
            (try source.layers(layers, width: grid.width, height: grid.height, format: .rgba32Float), try source.layers(layers, width: grid.width, height: grid.height, format: .rgba32Float))
        }
        let (moments, fit) = (pairs[0], pairs[1])
        func averaged(_ input: any MTLTexture, _ output: any MTLTexture, column: UInt32, tolerance: Float = 0) -> Pass {
            ImageGPU.kernel(
                "guided_average", into: output, reading: [input], buffers: [.value(GuidedAverageParameters(radius: reach, column: column, tolerance: tolerance))], grid: .threads(grid))
        }
        return [
            ImageGPU.kernel("guided_moments", into: moments.0, reading: [source, guide ?? source], buffers: [light], grid: .threads(grid)),
            averaged(moments.0, moments.1, column: 0), averaged(moments.1, fit.0, column: 1, tolerance: variance), averaged(fit.0, fit.1, column: 0), averaged(fit.1, fit.0, column: 1),
            ImageGPU.kernel("guided_reconstruction", into: target, reading: [guide ?? source, fit.0], buffers: [light])
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.Grid {
    fileprivate static func threads(_ size: (width: Int, height: Int)) -> Self { .threads(MTLSize(width: size.width, height: size.height, depth: 1)) }
}

extension MTLTexture {
    fileprivate func layers(_ count: Int, width: Int, height: Int, format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
        let layout = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (layout.textureType, layout.arrayLength, layout.storageMode, layout.usage) = (.type2DArray, count, .private, [.shaderRead, .shaderWrite])
        return try device.texture(layout)
    }
}
