public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageOptics {
    public static func localTone(
        _ source: any MTLTexture, into target: any MTLTexture, cell: Int, stops: ToneStops, logLuminance: (any MTLTexture)? = nil, minimumLogLuminance: (any MTLTexture)? = nil, local: Double? = nil,
        surround: Double = 0, highlights: Float = 1, shadows: Float = 1, detail: Float = 1, pivot: Float = 0.18, baseMix: Float = 0,
        luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat, floor: Float = 1e-6, alpha: PixelAlpha = .premultiplied
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        let local = local ?? Double(cell)
        try RenderingError.require(
            (1...Int(Int32.max)).contains(cell) && (2...Int32(ToneStops.maximumSlices)).contains(stops.slices) && stops.slices.isMultiple(of: 2) && stops.density.isFinite && stops.density >= 0
                && [local, surround].allSatisfy({ $0.isFinite && $0 >= 0 }) && [highlights, shadows, detail, pivot].allSatisfy(\.isFinite) && pivot > 0 && (0...1).contains(baseMix), .parameters)
        let (measurement, levels): ([Pass], any MTLTexture)
        switch logLuminance {
        case let supplied?:
            try ImageGPU.requireMatchingExtent([supplied], source)
            (measurement, levels) = ([], supplied)
        case nil:
            try RenderingError.require(floor.isFinite && floor > 0 && (0..<3).allSatisfy { luminance[$0].isFinite && luminance[$0] >= 0 }, .parameters)
            let measured = try ImageGPU.surface(source, format: .r32Float)
            let samples = LuminanceSamples(
                weights: .init(x: luminance.x, y: luminance.y, z: luminance.z), region: .init(left: 0, top: 0, right: Int32(source.width), bottom: Int32(source.height)), floor: floor,
                uncovered: .infinity, greatest: 0, logarithmic: 1, stored: alpha == .premultiplied ? 1 : 0)
            (measurement, levels) = ([ImageGPU.kernel("luminance_samples", into: measured, reading: [source], buffers: [.value(samples)])], measured)
        }
        let (minimum, range): ([Pass], any MTLTexture)
        switch (stops.density, minimumLogLuminance) {
        case (0, _): (minimum, range) = ([], levels)
        case (_, let supplied?):
            try ImageGPU.requireCompatible([supplied], source)
            (minimum, range) = ([], supplied)
        case (_, nil): (minimum, range) = try minimumValue(in: levels)
        }
        let width = 1 + (source.width - 1) / cell
        let height = 1 + (source.height - 1) / cell
        let pairs = Int(stops.slices / 2)
        let grid = MTLSize(width: width, height: height, depth: 1)
        let layers = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        layers.textureType = .type2DArray
        layers.arrayLength = pairs
        layers.storageMode = .private
        layers.usage = [.shaderRead, .shaderWrite]
        let slabs = try target.device.texture(layers)
        let cells = try ImageGPU.surface(target, width: width, height: height, format: .rg32Float)
        let samples = try ImageGPU.surface(target)
        let placed = ImageGPU.kernel("tone_stops", into: samples, reading: [source, levels, range], buffers: [.value(stops)])
        let splat = ImageGPU.kernel(
            "tone_splat", into: slabs, alsoWriting: [cells], reading: [samples], buffers: [.value(ToneSplatParameters(pitch: Int32(cell), slices: stops.slices))],
            grid: .threadgroups(grid, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)))
        let blurredSlabs = try Self.blurToneSlabs(slabs, descriptor: layers, grid: grid, sigma: spread(local, pitch: cell))
        let blurredCells = try ImageConvolution.smooth(spread(surround, pitch: cell), in: cells, maximumReach: max(width, height) - 1, border: .transparentBlack)
        let parameters = LocalToneParameters(highlights: highlights, shadows: shadows, detail: detail, scale: 1 / Float(cell), pivot: log2f(pivot), baseMix: baseMix)
        let graded = ImageGPU.kernel("local_tone", into: target, reading: [source, samples, slabs, cells], buffers: [.value(parameters)])
        return measurement + minimum + [placed, splat] + blurredSlabs + blurredCells + [graded]
    }

    private static func spread(_ radius: Double, pitch: Int) -> Double {
        let ratio = radius / Double(pitch)
        return sqrt(max(0, (-0.25).addingProduct(ratio, ratio)))
    }

    private static func blurToneSlabs(_ slabs: any MTLTexture, descriptor: MTLTextureDescriptor, grid: MTLSize, sigma: Double) throws(RenderingError) -> [Pass] {
        let weights = ImageConvolution.gaussianWeights(sigma: sigma, maximumReach: max(grid.width, grid.height) - 1)
        switch weights.count {
        case 1: return []
        default:
            let scratch = try slabs.device.texture(descriptor)
            let buffer = try slabs.device.buffer(copying: weights.span)
            let group = MTLSize(width: slabs.arrayLength, height: 1, depth: 1)
            return [(scratch, slabs), (slabs, scratch)].enumerated().map { axis, pair in
                ImageGPU.kernel(
                    "tone_blur", into: pair.0, reading: [pair.1], buffers: [.value(ToneBlurParameters(taps: UInt32(weights.count), vertical: UInt32(axis))), nil, .buffer(buffer)],
                    grid: .threadgroups(grid, threadsPerThreadgroup: group))
            }
        }
    }
}
