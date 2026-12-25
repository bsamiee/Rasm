public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageSampling: Sendable {
    public static func normalScores(of source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        return [ImageGPU.kernel("normal_scores", into: target, reading: [source])]
    }

    public static func paletteLabels(of source: any MTLTexture, means: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [means])
        try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        return [ImageGPU.kernel("palette_labels", into: target, reading: [source, means], buffers: [nil, ImageGPU.origin])]
    }

    public static func skyKey(of source: any MTLTexture, profile: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [profile])
        try RenderingError.require(profile.width >= 4 && profile.height >= 1, .parameters)
        return [ImageGPU.kernel("sky_key", into: target, reading: [source, profile], buffers: [nil, ImageGPU.origin])]
    }

    public static func coarseSky(from key: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let stride = SkyProfile.coarseStride
        let coarse = try ImageGPU.surface(key, width: (key.width - 1) / stride + 1, height: (key.height - 1) / stride + 1)
        return (coarse, try coarseSky(from: key, into: coarse))
    }

    public static func coarseSky(from key: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([], target, sampling: [key])
        return [ImageGPU.kernel("sky_coarse", into: target, reading: [key], buffers: [nil, ImageGPU.origin])]
    }

    public static func skyMatte(of source: any MTLTexture, key: any MTLTexture, reached: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source, key], target, sampling: [reached])
        return [ImageGPU.kernel("sky_matte", into: target, reading: [source, key, reached], buffers: [nil, ImageGPU.origin])]
    }

    public static func refinedSky(of source: any MTLTexture, matte: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [matte])
        return [ImageGPU.kernel("sky_refine", into: target, reading: [source, matte], buffers: [nil, ImageGPU.origin])]
    }
}

public enum ImageScope: Sendable {
    public static func histogram(
        from source: any MTLTexture, into target: any MTLTexture, binsPerStop: Float, exposure: (reference: Float, firstStop: Float)? = nil, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights,
        alpha: PixelAlpha = .straight
    ) throws(RenderingError) -> [Pass] {
        let resolveName: String =
            switch target.pixelFormat {
            case .rgba32Uint: "histogram_integer_counts"
            case .rgba32Float: "histogram_counts"
            default: throw RenderingError.unmet(.pixelFormat(target.pixelFormat))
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

    fileprivate static func requireCoordinates(width: Int32, height: Int32, in target: any MTLTexture) throws(RenderingError) {
        let limit = 1 << (Float.significandBitCount + 1)
        try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        try RenderingError.require(width > 0 && height > 0, .parameters)
        try RenderingError.require(Int(width) * Int(height) <= limit, .capacity(Int(width) * Int(height), limit: limit))
    }
}

// --- [SAMPLES] -------------------------------------------------------------------------

extension LuminanceSamples: SingleImageKernel { public static let function = "luminance_samples" }

extension ColorSamples: SingleImageKernel { public static let function = "color_samples" }

extension ChromaticChromaSamples: SingleImageKernel { public static let function = "chromatic_chroma" }

extension ClippingSamples: SingleImageKernel { public static let function = "clipping_samples" }

extension SpanParameters: SingleImageKernel { public static let function = "spans" }

extension ChromaticBandParameters: SingleImageKernel {
    public static let function = "chromatic_band"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(a.isFinite && b.isFinite && c.isFinite, .parameters) }
}

extension ReachSamples: ImageKernel {
    public static let function = "reach_samples"

    public func passes(from source: any MTLTexture, reference: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source, reference])]
    }
}

extension MeteringSamples: ImageKernel {
    public static let function = "metering_samples"

    public func passes(from source: any MTLTexture, bounds: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(bounds.width >= 2, .parameters)
        return [try ImageGPU.pass(self, into: target, matching: [source], sampling: [bounds])]
    }
}

extension StatisticTexel: ImageKernel {
    public static let function = "statistic_texel"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(target.width == 1 && target.height == 1, .parameters) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(source.width >= 2, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [source])]
    }
}

extension TileTonesParameters: ImageKernel {
    public static let function = "tile_tones"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(columns > 0 && rows > 0 && target.width == Int(columns) && target.height == Int(rows) && (0...1).contains(low) && (0...1).contains(high) && low <= high, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let tiles = MTLSize(width: Int(columns), height: Int(rows), depth: 1)
        return [try ImageGPU.pass(self, into: target, sampling: [source], grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)))]
    }
}

extension ChartPatchParameters: ImageKernel {
    public static let function = "chart_patches"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.height == 1 && columns > 0 && target.width.isMultiple(of: Int(columns)) && tapsAcross > 0 && tapsDown > 0 && sides.x > 0 && sides.y > 0, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, sampling: [source], buffers: [ImageGPU.origin])]
    }
}

// --- [LIGHTING] ------------------------------------------------------------------------

extension LightingLevels: SingleImageKernel { public static let function = "lighting_levels" }

extension LightingGradients: ImageKernel {
    public static let function = "lighting_gradients"

    public func passes(from source: any MTLTexture, across: any MTLTexture, down: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source, across, down])]
    }
}

extension LightingBand: ImageKernel {
    public static let function = "lighting_band"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(low >= 0 && high >= low, .parameters) }

    public func passes(from source: any MTLTexture, levels: any MTLTexture, ranks: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(Int(high) < ranks.width, .parameters)
        return [try ImageGPU.pass(self, into: target, matching: [source, levels], sampling: [ranks])]
    }
}

// --- [KEYS] ----------------------------------------------------------------------------

extension SkyProfile: ImageKernel {
    public static let function = "sky_profile"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.width == 4 && target.height == 1 && band.isFinite && band > 0 && band <= 1, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let grid = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: SkyProfile.threadCount, height: 1, depth: 1))
        return [try ImageGPU.pass(self, into: target, sampling: [source], grid: grid)]
    }
}

extension SkySweep: ImageKernel {
    public static let function = "sky_sweep"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(axis < 4 && (0...1).contains(retention), .parameters) }

    public func passes(from source: any MTLTexture, reached: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let extent = axis < 2 ? MTLSize(width: 1, height: target.height, depth: 1) : MTLSize(width: target.width, height: 1, depth: 1)
        return [try ImageGPU.pass(self, into: target, matching: [source, reached], buffers: [ImageGPU.origin], grid: .threads(extent))]
    }
}

extension PeakKey: ImageKernel {
    public static let function = "peak_key"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(stops.isFinite && within.isFinite && within >= 0, .parameters) }

    public func passes(
        from source: any MTLTexture, finest: any MTLTexture, fine: any MTLTexture, coarse: any MTLTexture, coarsest: any MTLTexture, brightest: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source, finest, fine, coarse, coarsest], sampling: [brightest], buffers: [ImageGPU.origin])] }
}

extension LevelKey: ImageKernel {
    public static let function = "level_key"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(softness.isFinite && softness >= 0, .parameters) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source], buffers: [ImageGPU.origin])]
    }
}

extension GeometryKey: ImageKernel {
    public static let function = "geometry_key"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(low.isFinite && high.isFinite, .parameters) }

    public func passes(from source: any MTLTexture, depth: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source, depth ?? source], buffers: [ImageGPU.origin])]
    }
}

// --- [SCOPES] --------------------------------------------------------------------------

extension WaveformParameters: SingleImageKernel {
    public static let function = "waveform"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try ImageScope.requireCoordinates(width: width, height: height, in: target) }
}

extension VectorscopeParameters: SingleImageKernel {
    public static let function = "vectorscope"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try ImageScope.requireCoordinates(width: width, height: height, in: target) }
}

extension ChromaticityParameters: SingleImageKernel {
    public static let function = "chromaticity"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try ImageScope.requireCoordinates(width: width, height: height, in: target) }
}
