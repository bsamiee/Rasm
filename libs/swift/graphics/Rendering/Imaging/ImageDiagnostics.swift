public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageSampling: Sendable {
    case luminance(LuminanceSamples)
    case color(ColorSamples)
    case clipping(ClippingSamples)
    case meter(MeteringSamples, bounds: any MTLTexture)
    case statistic(StatisticTexel)
    case ranks
    case paletteLabels(means: any MTLTexture)
    case lightingLevels(LightingLevels)
    case lightingGradients(LightingGradients, across: any MTLTexture, down: any MTLTexture)
    case lightingBand(LightingBand, levels: any MTLTexture, ranks: any MTLTexture)
    case chart(ChartPatchParameters)
    case sortKeys(SpanParameters)

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        let matches: [any MTLTexture] =
            switch self {
            case .statistic, .chart: []
            case .lightingGradients(_, let across, let down): [source, across, down]
            case .lightingBand(_, let levels, _): [source, levels]
            default: [source]
            }
        try ImageGPU.match(matches, target, "Image sampling")
        switch self {
        case .luminance(let record): return ImageGPU.kernel("luminance_samples", into: target, reading: [source], buffers: [.value(record)])
        case .color(let record): return ImageGPU.kernel("color_samples", into: target, reading: [source], buffers: [.value(record)])
        case .clipping(let record): return ImageGPU.kernel("clipping_samples", into: target, reading: [source], buffers: [.value(record)])
        case .meter(let record, let bounds):
            try ImageGPU.requireDisjoint([bounds], from: target, "Exposure meter")
            try PassGraph.require(bounds.width >= 2, subject: "Exposure meter", message: "Provide low and high bounds")
            return ImageGPU.kernel("metering_samples", into: target, reading: [source, bounds], buffers: [.value(record)])
        case .statistic(let record):
            try ImageGPU.requireDisjoint([source], from: target, "Sample statistic")
            try PassGraph.require(source.width >= 2 && target.width == 1 && target.height == 1, subject: "Sample statistic", message: "Reduce a two-texel statistic to one texel")
            return ImageGPU.kernel("statistic_texel", into: target, reading: [source], buffers: [.value(record)])
        case .ranks: return ImageGPU.kernel("normal_scores", into: target, reading: [source])
        case .paletteLabels(let means):
            try ImageGPU.requireDisjoint([means], from: target, "Palette labels")
            try PassGraph.require(target.pixelFormat == .rgba32Float, subject: "Palette labels", message: "Use a four-channel float texture for labels and positions")
            return Pass("palette_labels", bindings: [.texture(0): .texture(target), .texture(1): .texture(source), .texture(2): .texture(means), .buffer(1): ImageGPU.origin], library: .rendering)
        case .lightingLevels(let record): return ImageGPU.kernel("lighting_levels", into: target, reading: [source], buffers: [.value(record)])
        case .lightingGradients(let record, let across, let down): return ImageGPU.kernel("lighting_gradients", into: target, reading: [source, across, down], buffers: [.value(record)])
        case .lightingBand(let record, let levels, let ranks):
            try ImageGPU.requireDisjoint([ranks], from: target, "Lighting band")
            try PassGraph.require(record.low >= 0 && record.high >= record.low && Int(record.high) < ranks.width, subject: "Lighting band", message: "The requested bounds must fit the rank texture")
            return ImageGPU.kernel("lighting_band", into: target, reading: [source, levels, ranks], buffers: [.value(record)])
        case .chart(let record):
            try ImageGPU.requireDisjoint([source], from: target, "Chart patches")
            try PassGraph.require(
                target.height == 1 && record.columns > 0 && target.width.isMultiple(of: Int(record.columns)) && record.tapsAcross > 0 && record.tapsDown > 0 && record.sides.x > 0
                    && record.sides.y > 0, subject: "Chart patches", message: "Supply one output row of patch samples with valid grid, sides, and taps")
            return ImageGPU.kernel("chart_patches", into: target, reading: [source], buffers: [.value(record), ImageGPU.origin])
        case .sortKeys(let record): return ImageGPU.kernel("spans", into: target, reading: [source], buffers: [.value(record)])
        }
    }
}

public enum ImageScope: Sendable {
    case waveform(WaveformParameters)
    case vectorscope(VectorscopeParameters)
    case chromaticity(ChromaticityParameters)

    public func coordinates(from source: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try ImageGPU.match([source], target, "Image scope")
        let fields: (function: String, width: Int32, height: Int32, record: Pass.Argument) =
            switch self {
            case .waveform(let settings): ("waveform", settings.width, settings.height, .value(settings))
            case .vectorscope(let settings): ("vectorscope", settings.width, settings.height, .value(settings))
            case .chromaticity(let settings): ("chromaticity", settings.width, settings.height, .value(settings))
            }
        try PassGraph.require(
            fields.width > 0 && fields.height > 0 && Int64(fields.width) * Int64(fields.height) <= 1 << (Float.significandBitCount + 1) && target.pixelFormat == .rgba32Float, subject: "Image scope",
            message: "The coordinate texture must store signed, exact four-channel bin indices")
        return ImageGPU.kernel(fields.function, into: target, reading: [source], buffers: [fields.record])
    }

    public static func histogram(
        from source: any MTLTexture, into target: any MTLTexture, binsPerStop: Int32, luminance: SIMD3<Float> = SIMD3(0.2126, 0.7152, 0.0722)
    ) throws(MetalPipelineError) -> [Pass] {
        try PassGraph.require(
            binsPerStop > 0 && target.height == 1 && target.pixelFormat == .rgba32Float, subject: "Histogram", message: "Provide a one-row RGBA32Float destination with one pixel per bin")
        let settings = HistogramParameters(luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), binsPerStop: binsPerStop, bins: UInt32(target.width))
        let length = target.width * MemoryLayout<SIMD4<UInt32>>.stride
        let counters: any MTLBuffer =
            switch target.device.makeBuffer(length: length, options: .storageModePrivate) {
            case let buffer?: buffer
            case nil: throw .init(subject: "Histogram", reason: .resourceCreationFailed("Histogram counters"))
            }
        let clear = Pass.encode(label: "Clear histogram", writes: [counters], stages: .blit) { scope in scope.fill(buffer: counters, range: 0..<length, value: 0) }
        let extent = MTLSize(width: source.width, height: source.height, depth: 1)
        let accumulate = Pass(
            "histogram_accumulate", bindings: [.texture(0): .texture(source), .buffer(0): .value(settings), .buffer(1): ImageGPU.origin, .buffer(2): .buffer(counters)], library: .rendering,
            grid: .threads(extent))
        let resolve = Pass("histogram_counts", bindings: [.texture(0): .texture(target), .buffer(1): ImageGPU.origin, .buffer(2): .buffer(counters)], library: .rendering)
        return [clear, accumulate, resolve]
    }

    public static func digest(of source: any MTLTexture, using renderer: Renderer) async throws(MetalPipelineError) -> SIMD4<UInt32> {
        let sums = try ImageGPU.buffer([SIMD4<UInt32>.zero], on: renderer.device)
        let size = MTLSize(width: source.width, height: source.height, depth: 1)
        _ = try await renderer.run([Pass("texture_digest", bindings: [.texture(0): .texture(source), .buffer(0): .buffer(sums)], library: .rendering, grid: .threads(size))])
        return unsafe sums.contents().load(as: SIMD4<UInt32>.self)
    }
}
