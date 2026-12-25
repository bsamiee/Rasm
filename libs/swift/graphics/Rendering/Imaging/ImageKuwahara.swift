public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageKuwahara: Sendable {
    case sectors(
        radius: Float, uniformity: Float, sharpness: Float, eccentricity: Float, coverage: (any MTLTexture)? = nil, least: Float = 0, impasto: Float = 0, finish: KuwaharaFinishParameters = .init())
    case quadrants(radius: Int, finish: KuwaharaFinishParameters = .init())

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .sectors(let radius, let uniformity, let sharpness, let eccentricity, let coverage, let least, let impasto, let finish):
            return try Self.sectors(radius, uniformity, sharpness, eccentricity, coverage: coverage, least: least, impasto: impasto, finish: finish, from: source, into: target)
        case .quadrants(let radius, let finish): return try Self.quadrants(radius, finish: finish, from: source, into: target)
        }
    }

    private static func sectors(
        _ radius: Float, _ uniformity: Float, _ sharpness: Float, _ eccentricity: Float, coverage: (any MTLTexture)?, least: Float, impasto: Float, finish: KuwaharaFinishParameters,
        from source: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let reads = coverage.map { [$0] } ?? []
        try ImageGPU.requireDisjoint(reads, from: target)
        let limit = target.device.maximumTexture2DExtent
        let stretch = 1 + eccentricity
        let peak = coverage == nil ? radius : max(radius, abs(radius * least))
        try RenderingError.require(
            radius.isFinite && radius >= 0 && least.isFinite && (0...Float((limit - 1) / 6)).contains(uniformity) && sharpness.isFinite && sharpness >= 0 && stretch.isFinite && stretch > 0
                && peak * max(stretch, 1 / stretch) <= Float(limit) && impasto.isFinite && impasto >= 0 && finish.isValid, .parameters)
        let reduced = try ImageConvolution.halved(source, times: coverage == nil ? ImageConvolution.halvings(for: Double(peak) / 2, in: source) : 0)
        let picture = reduced.texture
        let ratio = Float(min(picture.width, picture.height)) / Float(min(source.width, source.height))
        let isDirect = reduced.passes.isEmpty && impasto == 0
        let tensor = try ImageGPU.surface(picture)
        let scharr = try ImageConvolution(size: SIMD2(3, 3), weights: [3, 0, -3, 10, 0, -10, 3, 0, -3].map { Float($0) / 32 })
        let derivatives = try target.device.buffer(copying: (scharr.weights + scharr.transposed.weights).span)
        let gradients = try scharr.sweep(weights: derivatives, into: tensor, reading: picture, function: "convolution_tensor_tiled")
        let smoothing = try ImageConvolution.smooth(Double(uniformity * ratio), in: tensor, maximumReach: (limit - 1) / 2)
        let settings = ImageGPU.attach(
            KuwaharaSectorParameters(radius: .init(coverage: .init(), value: radius * ratio, least: least), sharpness: sharpness, eccentricity: eccentricity, finish: isDirect ? finish : .init()),
            [(\.radius.coverage, coverage)])
        let paint = isDirect ? target : try ImageGPU.surface(picture)
        let painted = ImageGPU.kernel("kuwahara_sectors", into: paint, reading: [picture, tensor], buffers: [.value(settings), ImageGPU.origin], indirectReads: reads)
        let strokes = BrushResolveParameters(finish: finish, impasto: impasto, length: 2 * peak, bristle: max(1, peak / 4))
        let resolved = isDirect ? [] : [ImageGPU.kernel("brush_resolve", into: target, reading: [source, paint, tensor], buffers: [.value(strokes), ImageGPU.origin])]
        return reduced.passes + [gradients] + smoothing + [painted] + resolved
    }

    private static func quadrants(_ radius: Int, finish: KuwaharaFinishParameters, from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let limit = target.device.maximumTexture2DExtent
        try RenderingError.require(radius >= 0 && radius <= limit - max(source.width, source.height) && finish.isValid, .parameters)
        let wide = source.width + radius
        let high = source.height + radius
        let rowMeans = try ImageGPU.surface(target, width: wide)
        let wideSquares = try ImageGPU.surface(target, width: wide)
        let means = try ImageGPU.surface(target, width: wide, height: high)
        let squares = try ImageGPU.surface(target, width: wide, height: high)
        let reach = Int32(radius)
        let row = ImageGPU.kernel(
            "box_moments", into: rowMeans, alsoWriting: [wideSquares], reading: [source, source],
            buffers: [.value(BoxMomentsParameters(reach: reach, across: 1, down: 0, squareValues: 1)), ImageGPU.origin])
        let col = ImageGPU.kernel(
            "box_moments", into: means, alsoWriting: [squares], reading: [rowMeans, wideSquares],
            buffers: [.value(BoxMomentsParameters(reach: reach, across: 0, down: 1, squareValues: 0)), ImageGPU.origin])
        let choose = ImageGPU.kernel("kuwahara_quadrants", into: target, reading: [means, squares, source], buffers: [.value(KuwaharaQuadrantParameters(reach: reach, finish: finish))])
        return [row, col, choose]
    }

    public static func variedQuadrants(
        from source: any MTLTexture, integral: any MTLTexture, squares: any MTLTexture, radius: Float, into target: any MTLTexture, coverage: (any MTLTexture)? = nil, least: Float = 0,
        finish: KuwaharaFinishParameters = .init(), fractional: Bool = false
    ) throws(RenderingError) -> Pass {
        let reads = coverage.map { [$0] } ?? []
        try ImageGPU.match([source, integral, squares], target)
        try ImageGPU.requireDisjoint(reads, from: target)
        try RenderingError.require(radius >= 0 && least.isFinite && max(radius, abs(radius * least)) <= Float(Int32.max / 2) && finish.isValid, .parameters)
        let settings = ImageGPU.attach(KuwaharaQuadrantVariedParameters(reach: .init(coverage: .init(), value: radius, least: least), finish: finish), [(\.reach.coverage, coverage)])
        return ImageGPU.kernel(
            fractional ? "kuwahara_quadrants_fractional" : "kuwahara_quadrants_varied", into: target, reading: [integral, squares, source], buffers: [.value(settings)], indirectReads: reads)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KuwaharaFinishParameters {
    fileprivate var isValid: Bool {
        (0...1).contains(hold) && low >= 0 && high >= low && high.isFinite && relief >= 0 && relief.isFinite && pitch.isFinite && pitch >= 0
            && (relief == 0
                || (pitch > 0 && weave.rotation.isFinite && weave.pitchRatio > 0 && (pitch * weave.pitchRatio).isFinite && (0...1).contains(weave.raisedYarn) && (0...1).contains(weave.recessedYarn)
                    && (0...1).contains(weave.slub) && (0...1).contains(weave.tooth)))
    }
}
