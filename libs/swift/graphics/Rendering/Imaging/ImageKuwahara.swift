public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageConvolution: Sendable {
    private static let tileGroup = MTLSize(width: 32, height: 8, depth: 1)

    public let size: SIMD2<Int32>
    public let origin: SIMD2<Int32>
    public let across: TextureWrapMode
    public let down: TextureWrapMode
    public let weights: [Float]

    public init(size: SIMD2<Int32>, weights: [Float], origin: SIMD2<Int32>? = nil, across: TextureWrapMode = .clamp, down: TextureWrapMode = .clamp) throws(RenderingError) {
        try RenderingError.require(size.x > 0 && size.y > 0 && Int(size.x) * Int(size.y) == weights.count && weights.allSatisfy(\.isFinite), .parameters)
        self.size = size
        self.origin = origin ?? SIMD2(-(size.x / 2), -(size.y / 2))
        self.across = across
        self.down = down
        self.weights = weights
    }

    public var transposed: Self {
        get throws(RenderingError) {
            let columns = Int(size.x)
            let rows = Int(size.y)
            let transpose = weights.indices.map { weights[($0 % rows) * columns + $0 / rows] }
            return try .init(size: SIMD2(size.y, size.x), weights: transpose, origin: SIMD2(origin.y, origin.x), across: down, down: across)
        }
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try Self.sweep(fitsTile ? "convolution_tiled" : "convolution", window, weights: weights, tiled: fitsTile, from: source, into: target)
    }

    public static func features(from source: any MTLTensor, weights: any MTLTensor, bias: any MTLTensor, negativeSlope: Float, into target: any MTLTensor) throws(RenderingError) -> Pass {
        let tensors = [source, weights, bias, target]
        try RenderingError.require(tensors.allSatisfy { $0.device === target.device }, .sameDevice)
        try RenderingError.require(!tensors.dropLast().contains { StorageIdentity.overlaps($0, target) }, .disjointStorage)
        try RenderingError.require(negativeSlope.isFinite && tensors.allSatisfy { $0.dataType == .float32 && $0.usage.contains(.compute) }, .parameters)
        let input = source.dimensions.extents
        let filter = weights.dimensions.extents
        let output = target.dimensions.extents
        let (width, height, kernel) = (Int(feature_width), Int(feature_height), Int(feature_kernel))
        func count(_ extent: Int, _ block: Int) -> Int { 1 + (extent - 1) / block }
        try RenderingError.require(tensors.allSatisfy { $0.dimensions.rank > 0 && $0.dimensions.extents.allSatisfy { (1...Int(Int32.max)).contains($0) } }, .parameters)
        let channels = output[0]
        try RenderingError.require(bias.dimensions.extents == [channels], .parameters)
        let bands = count(channels, Int(feature_channels))
        let (shader, groups): (String, MTLSize)
        switch input.count {
        case 2 where filter == [channels, input[0]] && output == [channels, input[1]]:
            shader = "dense_features"
            groups = MTLSize(width: bands, height: count(input[1], width * height), depth: 1)
        case 4 where filter == [channels, input[0], kernel, kernel] && output == [channels, input[1] - kernel + 1, input[2] - kernel + 1, input[3]]:
            try RenderingError.require(bands <= Int(Int32.max) / output[3], .parameters)
            shader = "spatial_features"
            groups = MTLSize(width: count(output[1], width), height: count(output[2], height), depth: bands * output[3])
        default: throw .init(.unmet(.parameters))
        }
        return Pass(
            shader, bindings: [.tensor(0): .tensor(source), .tensor(2): .tensor(weights), .tensor(3): .tensor(bias), .tensor(4): .tensor(target), .buffer(5): .value(negativeSlope)],
            library: .rendering, grid: .cooperative(groups, simdgroups: Int(feature_simdgroups)))
    }

    public static func adaptiveSharpen(
        _ source: any MTLTexture, into target: any MTLTexture, luminance: SIMD3<Float>, amount: Float = 0.5, radius: Float = 1, contrast: ClosedRange<Float> = 0.2...0.85
    ) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            amount.isFinite && amount >= 0 && radius.isFinite && radius >= 0 && contrast.lowerBound >= 0 && contrast.upperBound.isFinite
                && [luminance.x, luminance.y, luminance.z].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
        let parameters = AdaptiveSharpenParameters(
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), amount: amount, radius: radius, onset: contrast.lowerBound, ceiling: contrast.upperBound)
        return ImageGPU.kernel("adaptive_sharpen", into: target, reading: [source], buffers: [.value(parameters)])
    }

    var window: Convolution { Convolution(width: UInt32(size.x), height: UInt32(size.y), originX: origin.x, originY: origin.y, across: across, down: down) }

    var fitsTile: Bool { (Self.tileGroup.width + Int(size.x) - 1) * (Self.tileGroup.height + Int(size.y) - 1) <= 1_024 }

    func sharesWindow(with other: Self) -> Bool { size == other.size && origin == other.origin && across == other.across && down == other.down }

    static func sweep(
        _ shader: String, _ parameters: borrowing some BitwiseCopyable, weights: [Float], tiled: Bool, from source: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try ImageGPU.requireDisjoint([source], from: target)
        let weights = try target.device.buffer(copying: weights.span)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return ImageGPU.kernel(
            shader, into: target, reading: [source], buffers: [.value(parameters), ImageGPU.origin, .buffer(weights)], grid: .threads(extent, threadsPerThreadgroup: tiled ? tileGroup : nil))
    }
}

public enum ImageKuwahara: Sendable {
    case sectors(radius: Float, uniformity: Float, sharpness: Float, eccentricity: Float, coverage: (any MTLTexture)? = nil, least: Float = 0, finish: KuwaharaFinishParameters = .init())
    case quadrants(radius: Int, finish: KuwaharaFinishParameters = .init())

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source], target)
        switch self {
        case .sectors(let radius, let uniformity, let sharpness, let eccentricity, let coverage, let least, let finish):
            return try Self.sectors(radius, uniformity, sharpness, eccentricity, coverage: coverage, least: least, finish: finish, from: source, into: target)
        case .quadrants(let radius, let finish): return try Self.quadrants(radius, finish: finish, from: source, into: target)
        }
    }

    public static func variedQuadrants(
        from source: any MTLTexture, integral: any MTLTexture, squares: any MTLTexture, radius: Float, into target: any MTLTexture, coverage: (any MTLTexture)? = nil, least: Float = 0,
        finish: KuwaharaFinishParameters = .init()
    ) throws(RenderingError) -> Pass {
        let reads = coverage.map { [$0] } ?? []
        try ImageGPU.requireMatchingExtent([source], target)
        let tables: [any MTLTexture] = [integral, squares]
        try RenderingError.require(tables.allSatisfy { $0.textureType == .type2D }, .textureType(.type2D))
        try RenderingError.require(tables.allSatisfy { $0.device === target.device }, .sameDevice)
        try RenderingError.require(tables.allSatisfy { $0.width > target.width && $0.height > target.height }, .matchingExtent)
        try ImageGPU.requireDisjoint(tables + reads, from: target)
        try RenderingError.require(radius.isFinite && radius >= 0 && least.isFinite && finish.isValid, .parameters)
        let settings = ImageGPU.attach(KuwaharaQuadrantVariedParameters(reach: .init(coverage: .init(), value: radius, least: least), finish: finish), [(\.reach.coverage, coverage)])
        return ImageGPU.kernel("kuwahara_quadrants_varied", into: target, reading: [integral, squares, source], buffers: [.value(settings)], indirectReads: reads)
    }

    private static func sectors(
        _ radius: Float, _ uniformity: Float, _ sharpness: Float, _ eccentricity: Float, coverage: (any MTLTexture)?, least: Float, finish: KuwaharaFinishParameters, from source: any MTLTexture,
        into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let reads = coverage.map { [$0] } ?? []
        try ImageGPU.requireDisjoint([source] + reads, from: target)
        let limit = Float(target.device.maximumTexture2DExtent)
        let stretch = 1 + eccentricity
        let peak = max(abs(radius), abs(radius * least))
        try RenderingError.require(
            radius.isFinite && radius >= 0 && least.isFinite && uniformity.isFinite && (0...2_730).contains(uniformity) && sharpness.isFinite && sharpness >= 0 && stretch.isFinite && stretch > 0
                && peak * max(stretch, 1 / stretch) <= limit && finish.isValid, .parameters)
        let tensor = try ImageGPU.surface(target)
        let scharr = try ImageConvolution(size: SIMD2(3, 3), weights: [3, 0, -3, 10, 0, -10, 3, 0, -3].map { Float($0) / 32 })
        let gradients = try ImageConvolution.sweep("convolution_tensor_tiled", scharr.window, weights: scharr.weights + scharr.transposed.weights, tiled: true, from: source, into: tensor)
        let smoothing: (passes: [Pass], tensor: any MTLTexture) =
            switch uniformity {
            case 0: ([], tensor)
            default: try blurred(tensor, sigma: uniformity, through: ImageGPU.surface(target), into: ImageGPU.surface(target))
            }
        let settings = ImageGPU.attach(
            KuwaharaSectorParameters(radius: .init(coverage: .init(), value: radius, least: least), sharpness: sharpness, eccentricity: eccentricity, finish: finish), [(\.radius.coverage, coverage)])
        let resolve = ImageGPU.kernel("kuwahara_sectors", into: target, reading: [source, smoothing.tensor], buffers: [.value(settings), ImageGPU.origin], indirectReads: reads)
        return [gradients] + smoothing.passes + [resolve]
    }

    private static func blurred(_ source: any MTLTexture, sigma: Float, through row: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> (passes: [Pass], tensor: any MTLTexture) {
        let reach = Int32(ceil(3 * sigma))
        let weights = (-reach...reach).map { tap in
            let t = Float(tap) / sigma
            return exp(-0.5 * t * t)
        }
        let sum = weights.reduce(0, +)
        let sweep = try ImageConvolution(size: SIMD2(2 * reach + 1, 1), weights: weights.map { $0 / sum })
        return ([try sweep.pass(from: source, into: row), try sweep.transposed.pass(from: row, into: target)], target)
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
        let row = Pass(
            "box_moments",
            bindings: Pass.bindings([rowMeans, wideSquares, source, source], buffers: [.value(BoxMomentsParameters(reach: reach, across: 1, down: 0, squareValues: 1)), ImageGPU.origin]),
            library: .rendering)
        let col = Pass(
            "box_moments",
            bindings: Pass.bindings([means, squares, rowMeans, wideSquares], buffers: [.value(BoxMomentsParameters(reach: reach, across: 0, down: 1, squareValues: 0)), ImageGPU.origin]),
            library: .rendering)
        let choose = ImageGPU.kernel("kuwahara_quadrants", into: target, reading: [means, squares, source], buffers: [.value(KuwaharaQuadrantParameters(reach: reach, finish: finish))])
        return [row, col, choose]
    }
}

extension KuwaharaFinishParameters {
    fileprivate var isValid: Bool {
        (0...1).contains(hold) && low >= 0 && high >= low && high.isFinite && relief >= 0 && relief.isFinite && pitch.isFinite && pitch >= 0
            && (relief == 0
                || (pitch > 0 && weave.rotation.isFinite && weave.pitchRatio > 0 && (pitch * weave.pitchRatio).isFinite && (0...1).contains(weave.raisedYarn) && (0...1).contains(weave.recessedYarn)
                    && (0...1).contains(weave.slub) && (0...1).contains(weave.tooth)))
    }
}
