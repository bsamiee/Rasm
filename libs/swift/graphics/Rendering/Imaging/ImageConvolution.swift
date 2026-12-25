internal import Darwin
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageConvolution: Sendable {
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
            let transpose = min(rows, columns) == 1 ? weights : weights.indices.map { weights[($0 % rows) * columns + $0 / rows] }
            return try .init(size: SIMD2(size.y, size.x), weights: transpose, origin: SIMD2(origin.y, origin.x), across: down, down: across)
        }
    }

    var window: Convolution { Convolution(width: UInt32(size.x), height: UInt32(size.y), originX: origin.x, originY: origin.y, across: across, down: down) }

    var tile: MTLSize? {
        let (width, height) = size.x == 1 && size.y > 1 ? (8, 32) : (32, 8)
        return (width + Int(size.x) - 1) * (height + Int(size.y) - 1) <= 1_024 ? MTLSize(width: width, height: height, depth: 1) : nil
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try sweep(weights: target.device.buffer(copying: weights.span), into: target, reading: source)]
    }

    func sweep(weights: any MTLBuffer, into target: any MTLTexture, reading source: any MTLTexture, function: String? = nil, parameters: Pass.Argument? = nil) throws(RenderingError) -> Pass {
        try ImageGPU.requireDisjoint([source], from: target)
        try RenderingError.require(Int(origin.x) + target.width + Int(size.x) - 1 <= Int(Int32.max) && Int(origin.y) + target.height + Int(size.y) - 1 <= Int(Int32.max), .parameters)
        let group = tile
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return ImageGPU.kernel(
            function ?? (group == nil ? "convolution" : "convolution_tiled"), into: target, reading: [source], buffers: [parameters ?? .value(window), ImageGPU.origin, .buffer(weights)],
            grid: .threads(extent, threadsPerThreadgroup: group))
    }

    func sharesWindow(with other: Self) -> Bool { size == other.size && origin == other.origin && across == other.across && down == other.down }

    static func gaussianWeights(sigma: Double, maximumReach: Int) -> [Float] {
        let reach = Int(min(ceil(3 * sigma), Double(maximumReach)))
        switch reach {
        case 0: return [1]
        default:
            let weights = (-reach...reach).map { tap in
                let distance = Double(tap) / sigma
                return exp(-0.5 * distance * distance)
            }
            let sum = weights.reduce(0, +)
            return weights.map { Float($0 / sum) }
        }
    }

    static func halvings(for sigma: Double, in image: any MTLTexture) -> Int { sigma > 4 ? min(max(1, Int(log2(sigma / 3))), max(0, Int(log2(Double(min(image.width, image.height)))) - 5)) : 0 }

    static func halved(_ image: any MTLTexture, times: Int) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let levels = try (0..<times).map { level throws(RenderingError) in try ImageGPU.surface(image, width: max(1, image.width >> (level + 1)), height: max(1, image.height >> (level + 1))) }
        let passes = zip([image] + levels, levels).map { finer, coarser in ImageGPU.kernel("image_pyramid", into: coarser, reading: [finer], buffers: [nil, ImageGPU.origin]) }
        return (passes, levels.last ?? image)
    }

    static func smooth(_ sigma: Double, in image: any MTLTexture, maximumReach: Int, border: TextureWrapMode = .clamp) throws(RenderingError) -> [Pass] {
        let reduced = try halved(image, times: border == .clamp ? halvings(for: sigma, in: image) : 0)
        let isReduced = !reduced.passes.isEmpty
        func weights(_ extent: Int, _ held: Int) -> [Float] {
            let scale = Double(extent) / Double(held)
            let resampling = isReduced ? (5 * scale * scale - 1) / 12 : 0
            return gaussianWeights(sigma: max(0, sigma * sigma - resampling).squareRoot() / scale, maximumReach: maximumReach)
        }
        let row = weights(image.width, reduced.texture.width)
        let column = weights(image.height, reduced.texture.height)
        switch (row.count, column.count) {
        case (1, 1): return []
        default:
            let scratch = try ImageGPU.surface(reduced.texture, format: reduced.texture.pixelFormat)
            let across = try Self(size: SIMD2(Int32(row.count), 1), weights: row, across: border, down: border)
            let down = try Self(size: SIMD2(1, Int32(column.count)), weights: column, across: border, down: border)
            let enlarged = isReduced ? [ImageGPU.kernel("cubic_upsample", into: image, reading: [reduced.texture])] : []
            return try reduced.passes + across.passes(from: reduced.texture, into: scratch) + down.passes(from: scratch, into: reduced.texture) + enlarged
        }
    }

    public static func restoringDetail(
        of source: any MTLTexture, from reference: any MTLTexture, to estimate: any MTLTexture, into target: any MTLTexture, isDenoised: Bool = false
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [reference, estimate])
        return [ImageGPU.kernel(isDenoised ? "denoise_residual" : "apply_residual", into: target, reading: [source, reference, estimate], buffers: [nil, ImageGPU.origin])]
    }

    public static func adaptiveSharpen(
        _ source: any MTLTexture, into target: any MTLTexture, luminance: SIMD3<Float>, amount: Float = 0.5, radius: Float = 1, contrast: ClosedRange<Float> = 0.2...0.85
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            amount.isFinite && amount >= 0 && radius.isFinite && radius >= 0 && contrast.lowerBound >= 0 && contrast.upperBound.isFinite
                && [luminance.x, luminance.y, luminance.z].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
        let parameters = AdaptiveSharpenParameters(
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), amount: amount, radius: radius, onset: contrast.lowerBound, ceiling: contrast.upperBound)
        return [ImageGPU.kernel("adaptive_sharpen", into: target, reading: [source], buffers: [.value(parameters)])]
    }

    public static func features(from source: any MTLTensor, weights: any MTLTensor, bias: any MTLTensor, negativeSlope: Float, into target: any MTLTensor) throws(RenderingError) -> [Pass] {
        let tensors = [source, weights, bias, target]
        try RenderingError.require(tensors.allSatisfy { $0.device === target.device }, .sameDevice)
        try RenderingError.require(!tensors.dropLast().contains { StorageIdentity.overlaps($0, target) }, .disjointStorage)
        try RenderingError.require(negativeSlope.isFinite && tensors.allSatisfy { $0.dataType == .float32 && $0.usage.contains(.compute) }, .parameters)
        let input = source.dimensions.extents
        let filter = weights.dimensions.extents
        let output = target.dimensions.extents
        let (width, height, kernel) = (Convolution.featureWidth, Convolution.featureHeight, Convolution.featureKernel)
        func count(_ extent: Int, _ block: Int) -> Int { 1 + (extent - 1) / block }
        try RenderingError.require(tensors.allSatisfy { $0.dimensions.rank > 0 && $0.dimensions.extents.allSatisfy { (1...Int(Int32.max)).contains($0) } }, .parameters)
        let channels = output[0]
        try RenderingError.require(bias.dimensions.extents == [channels], .parameters)
        let bands = count(channels, Convolution.featureChannels)
        let (shader, groups): (String, MTLSize)
        switch input.count {
        case 2 where filter == [channels, input[0]] && output == [channels, input[1]]:
            shader = "dense_features"
            groups = MTLSize(width: bands, height: count(input[1], width * height), depth: 1)
        case 4 where filter == [channels, input[0], kernel, kernel] && output == [channels, input[1] - kernel + 1, input[2] - kernel + 1, input[3]]:
            try RenderingError.require(bands <= Int(Int32.max) / output[3], .parameters)
            shader = "spatial_features"
            groups = MTLSize(width: count(output[1], width), height: count(output[2], height), depth: bands * output[3])
        default: throw .unmet(.parameters)
        }
        return [
            Pass(
                shader, bindings: Pass.bindings(buffers: [.tensor(source), nil, .tensor(weights), .tensor(bias), .tensor(target), .value(negativeSlope)]), library: .rendering,
                grid: .cooperative(groups, simdgroups: Convolution.featureSIMDGroups))
        ]
    }
}
