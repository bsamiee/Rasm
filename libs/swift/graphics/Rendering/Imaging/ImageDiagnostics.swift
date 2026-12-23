public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageSampling: Sendable {
    case luminance(LuminanceSamples)
    case color(ColorSamples)
    case reach(ReachSamples, reference: any MTLTexture)
    case chromaticChroma(ChromaticChromaSamples)
    case chromaticBand(ChromaticBandParameters)
    case tileTones(TileTonesParameters)
    case clipping(ClippingSamples)
    case meter(MeteringSamples, bounds: any MTLTexture)
    case statistic(StatisticTexel)
    case ranks
    case paletteLabels(means: any MTLTexture)
    case lightingLevels(LightingLevels)
    case lightingGradients(LightingGradients, across: any MTLTexture, down: any MTLTexture)
    case lightingBand(LightingBand, levels: any MTLTexture, ranks: any MTLTexture)
    case skyProfile(SkyProfile)
    case skyKey(profile: any MTLTexture)
    case skyCoarse
    case skySweep(SkySweep, reached: any MTLTexture)
    case skyMatte(key: any MTLTexture, reached: any MTLTexture)
    case skyRefine(matte: any MTLTexture)
    case peakKey(PeakKey, finest: any MTLTexture, fine: any MTLTexture, coarse: any MTLTexture, coarsest: any MTLTexture, brightest: any MTLTexture)
    case levelKey(LevelKey)
    case geometryKey(GeometryKey, depth: (any MTLTexture)? = nil)
    case chart(ChartPatchParameters)
    case sortKeys(SpanParameters)

    public static func coarseSky(from key: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let stride = Int(sky_coarse_stride)
        let coarse = try ImageGPU.surface(key, width: (key.width - 1) / stride + 1, height: (key.height - 1) / stride + 1)
        return (coarse, try Self.skyCoarse.pass(from: key, into: coarse))
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let (aligned, sampled): ([any MTLTexture], [any MTLTexture]) =
            switch self {
            case .statistic, .chart, .tileTones, .skyProfile, .skyCoarse: ([], [source])
            case .reach(_, let reference): ([source, reference], [])
            case .lightingGradients(_, let across, let down): ([source, across, down], [])
            case .lightingBand(_, let levels, let ranks): ([source, levels], [ranks])
            case .skySweep(_, let reached): ([source, reached], [])
            case .skyMatte(let key, let reached): ([source, key], [reached])
            case .peakKey(_, let finest, let fine, let coarse, let coarsest, let brightest): ([source, finest, fine, coarse, coarsest], [brightest])
            case .geometryKey(_, let depth): ([source] + (depth.map { [$0] } ?? []), [])
            case .meter(_, let bounds): ([source], [bounds])
            case .paletteLabels(let means): ([source], [means])
            case .skyKey(let profile): ([source], [profile])
            case .skyRefine(let matte): ([source], [matte])
            default: ([source], [])
            }
        try ImageGPU.match(aligned, target, sampling: sampled)
        switch self {
        case .luminance(let record): return ImageGPU.kernel("luminance_samples", into: target, reading: [source], buffers: [.value(record)])
        case .color(let record): return ImageGPU.kernel("color_samples", into: target, reading: [source], buffers: [.value(record)])
        case .reach(let record, let reference): return ImageGPU.kernel("reach_samples", into: target, reading: [source, reference], buffers: [.value(record)])
        case .chromaticChroma(let record): return ImageGPU.kernel("chromatic_chroma", into: target, reading: [source], buffers: [.value(record)])
        case .chromaticBand(let record):
            try RenderingError.require(record.a.isFinite && record.b.isFinite && record.c.isFinite, .parameters)
            return ImageGPU.kernel("chromatic_band", into: target, reading: [source], buffers: [.value(record)])
        case .tileTones(let record):
            try RenderingError.require(
                record.columns > 0 && record.rows > 0 && target.width == Int(record.columns) && target.height == Int(record.rows) && record.low.isFinite && record.high.isFinite
                    && (0...1).contains(record.low) && (0...1).contains(record.high) && record.low <= record.high, .parameters)
            let grid = Pass.Grid.threadgroups(MTLSize(width: Int(record.columns), height: Int(record.rows), depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            return ImageGPU.kernel("tile_tones", into: target, reading: [source], buffers: [.value(record)], grid: grid)
        case .clipping(let record): return ImageGPU.kernel("clipping_samples", into: target, reading: [source], buffers: [.value(record)])
        case .meter(let record, let bounds):
            try RenderingError.require(bounds.width >= 2, .parameters)
            return ImageGPU.kernel("metering_samples", into: target, reading: [source, bounds], buffers: [.value(record)])
        case .statistic(let record):
            try RenderingError.require(source.width >= 2 && target.width == 1 && target.height == 1, .parameters)
            return ImageGPU.kernel("statistic_texel", into: target, reading: [source], buffers: [.value(record)])
        case .ranks: return ImageGPU.kernel("normal_scores", into: target, reading: [source])
        case .paletteLabels(let means):
            try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
            return ImageGPU.kernel("palette_labels", into: target, reading: [source, means], buffers: [nil, ImageGPU.origin])
        case .lightingLevels(let record): return ImageGPU.kernel("lighting_levels", into: target, reading: [source], buffers: [.value(record)])
        case .lightingGradients(let record, let across, let down): return ImageGPU.kernel("lighting_gradients", into: target, reading: [source, across, down], buffers: [.value(record)])
        case .lightingBand(let record, let levels, let ranks):
            try RenderingError.require(record.low >= 0 && record.high >= record.low && Int(record.high) < ranks.width, .parameters)
            return ImageGPU.kernel("lighting_band", into: target, reading: [source, levels, ranks], buffers: [.value(record)])
        case .skyProfile(let record):
            try RenderingError.require(target.width == 4 && target.height == 1 && record.band.isFinite && record.band > 0 && record.band <= 1, .parameters)
            let grid = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Int(sky_profile_threads), height: 1, depth: 1))
            return ImageGPU.kernel("sky_profile", into: target, reading: [source], buffers: [.value(record)], grid: grid)
        case .skyKey(let profile):
            try RenderingError.require(profile.width >= 4 && profile.height >= 1, .parameters)
            return ImageGPU.kernel("sky_key", into: target, reading: [source, profile], buffers: [nil, ImageGPU.origin])
        case .skyCoarse: return ImageGPU.kernel("sky_coarse", into: target, reading: [source], buffers: [nil, ImageGPU.origin])
        case .skySweep(let record, let reached):
            try RenderingError.require(record.axis < 4 && (0...1).contains(record.retention), .parameters)
            let extent = record.axis < 2 ? MTLSize(width: 1, height: target.height, depth: 1) : MTLSize(width: target.width, height: 1, depth: 1)
            return ImageGPU.kernel("sky_sweep", into: target, reading: [source, reached], buffers: [.value(record), ImageGPU.origin], grid: .threads(extent))
        case .skyMatte(let key, let reached): return ImageGPU.kernel("sky_matte", into: target, reading: [source, key, reached], buffers: [nil, ImageGPU.origin])
        case .skyRefine(let matte): return ImageGPU.kernel("sky_refine", into: target, reading: [source, matte], buffers: [nil, ImageGPU.origin])
        case .peakKey(let record, let finest, let fine, let coarse, let coarsest, let brightest):
            try RenderingError.require(record.stops.isFinite && record.within.isFinite && record.within >= 0, .parameters)
            return ImageGPU.kernel("peak_key", into: target, reading: [source, finest, fine, coarse, coarsest, brightest], buffers: [.value(record), ImageGPU.origin])
        case .levelKey(let record):
            try RenderingError.require(record.softness.isFinite && record.softness >= 0, .parameters)
            return ImageGPU.kernel("level_key", into: target, reading: [source], buffers: [.value(record), ImageGPU.origin])
        case .geometryKey(let record, let depth):
            try RenderingError.require(record.low.isFinite && record.high.isFinite, .parameters)
            return ImageGPU.kernel("geometry_key", into: target, reading: [source, depth ?? source], buffers: [.value(record), ImageGPU.origin])
        case .chart(let record):
            try RenderingError.require(
                target.height == 1 && record.columns > 0 && target.width.isMultiple(of: Int(record.columns)) && record.tapsAcross > 0 && record.tapsDown > 0 && record.sides.x > 0
                    && record.sides.y > 0, .parameters)
            return ImageGPU.kernel("chart_patches", into: target, reading: [source], buffers: [.value(record), ImageGPU.origin])
        case .sortKeys(let record): return ImageGPU.kernel("spans", into: target, reading: [source], buffers: [.value(record)])
        }
    }
}

public enum ImageScope: Sendable {
    case waveform(WaveformParameters)
    case vectorscope(VectorscopeParameters)
    case chromaticity(ChromaticityParameters)

    public func coordinates(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        let fields: (function: String, width: Int32, height: Int32, record: Pass.Argument) =
            switch self {
            case .waveform(let settings): ("waveform", settings.width, settings.height, .value(settings))
            case .vectorscope(let settings): ("vectorscope", settings.width, settings.height, .value(settings))
            case .chromaticity(let settings): ("chromaticity", settings.width, settings.height, .value(settings))
            }
        try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        try RenderingError.require(fields.width > 0 && fields.height > 0, .parameters)
        try RenderingError.require(
            Int64(fields.width) * Int64(fields.height) <= 1 << (Float.significandBitCount + 1), .capacity(Int(fields.width) * Int(fields.height), limit: 1 << (Float.significandBitCount + 1)))
        return ImageGPU.kernel(fields.function, into: target, reading: [source], buffers: [fields.record])
    }

    public static func histogram(
        from source: any MTLTexture, into target: any MTLTexture, binsPerStop: Float, exposure: (reference: Float, firstStop: Float)? = nil,
        luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat, alpha: PixelAlpha = .straight
    ) throws(RenderingError) -> [Pass] {
        let resolveName: String =
            switch target.pixelFormat {
            case .rgba32Uint: "histogram_integer_counts"
            case .rgba32Float: "histogram_counts"
            default: throw RenderingError(.unmet(.pixelFormat(target.pixelFormat)))
            }
        let (reference, origin) = exposure ?? (1, 0)
        let floor = reference * exp2(origin)
        try ImageGPU.requireCompatible([source], target)
        try RenderingError.require(target.height == 1 && binsPerStop.isFinite && binsPerStop > 0 && reference.isFinite && reference > 0 && floor.isNormal, .parameters)
        let settings = HistogramAccumulate(
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), binsPerStop: binsPerStop, bins: UInt32(target.width), floor: floor, reference: reference, origin: origin,
            linearSpan: exposure == nil ? 1 : 0, alpha: alpha)
        let counters = try target.device.buffer(of: SIMD4<UInt32>.self, count: target.width)
        let clear = Pass.fill(counters, range: 0..<counters.length, value: 0)
        let extent = MTLSize(width: source.width, height: source.height, depth: 1)
        let accumulate = Pass("histogram_accumulate", bindings: Pass.bindings([source], buffers: [.value(settings), ImageGPU.origin, .buffer(counters)]), library: .rendering, grid: .threads(extent))
        let resolve = ImageGPU.kernel(resolveName, into: target, buffers: [nil, ImageGPU.origin, .buffer(counters)])
        return [clear, accumulate, resolve]
    }

    public static func digest(of source: any MTLTexture, using renderer: Renderer) async throws(RenderingError) -> SIMD4<UInt32> {
        let sums = try renderer.device.buffer(copying: SIMD4<UInt32>.zero)
        let size = MTLSize(width: source.width, height: source.height, depth: 1)
        _ = try await renderer.run([Pass("texture_digest", bindings: Pass.bindings([source], buffers: [.buffer(sums)]), library: .rendering, grid: .threads(size))])
        return unsafe sums.contents().load(as: SIMD4<UInt32>.self)
    }
}
