internal import Darwin
public import Encoding
internal import ImagingLayout
public import ShadingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageConvolution: Sendable {
    private static let tileGroup = MTLSize(width: 32, height: 8, depth: 1)

    public let size: SIMD2<Int32>
    public let origin: SIMD2<Int32>
    public let across: TextureWrapMode
    public let down: TextureWrapMode
    public let weights: [Float]

    public init(size: SIMD2<Int32>, weights: [Float], origin: SIMD2<Int32>? = nil, across: TextureWrapMode = .clamp, down: TextureWrapMode = .clamp) throws(DomainError<MetalPipelineReason>) {
        try ImageGPU.require(
            size.x > 0 && size.y > 0 && Int(size.x) * Int(size.y) == weights.count && weights.allSatisfy(\.isFinite), "Convolution", "Provide the stated number of finite kernel weights")
        self.size = size
        self.origin = origin ?? SIMD2(-(size.x / 2), -(size.y / 2))
        self.across = across
        self.down = down
        self.weights = weights
    }

    public var transposed: Self {
        get throws(DomainError<MetalPipelineReason>) {
            let columns = Int(size.x)
            let rows = Int(size.y)
            let transpose = weights.indices.map { weights[($0 % rows) * columns + $0 / rows] }
            return try .init(size: SIMD2(size.y, size.x), weights: transpose, origin: SIMD2(origin.y, origin.x), across: down, down: across)
        }
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> Pass {
        try ImageGPU.require(source !== target, "Convolution", "Convolution input and output must use distinct textures")
        return try Self.sweep(fitsTile ? "convolution_tiled" : "convolution", window, weights: weights, tiled: fitsTile, from: source, into: target)
    }

    var window: Convolution { Convolution(width: UInt32(size.x), height: UInt32(size.y), originX: origin.x, originY: origin.y, across: across, down: down) }

    var fitsTile: Bool { (Self.tileGroup.width + Int(size.x) - 1) * (Self.tileGroup.height + Int(size.y) - 1) <= 1_024 }

    func sharesWindow(with other: Self) -> Bool { size == other.size && origin == other.origin && across == other.across && down == other.down }

    static func sweep(
        _ shader: String, _ parameters: borrowing some BitwiseCopyable, weights: [Float], tiled: Bool, from source: any MTLTexture, into target: any MTLTexture
    ) throws(DomainError<MetalPipelineReason>) -> Pass {
        let weights = try ImageGPU.buffer(weights, on: target.device)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return ImageGPU.kernel(
            shader, into: target, reading: [source], buffers: [.value(parameters), ImageGPU.origin, .buffer(weights)], grid: .threads(extent, threadsPerThreadgroup: tiled ? tileGroup : nil))
    }
}

public enum ImageKuwahara: Sendable {
    case sectors(radius: Float, uniformity: Float, sharpness: Float, eccentricity: Float)
    case quadrants(radius: Int)

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try ImageGPU.match([source], target, "Kuwahara")
        switch self {
        case .sectors(let radius, let uniformity, let sharpness, let eccentricity): return try Self.sectors(radius, uniformity, sharpness, eccentricity, from: source, into: target)
        case .quadrants(let radius): return try Self.quadrants(radius, from: source, into: target)
        }
    }

    private static func sectors(
        _ radius: Float, _ uniformity: Float, _ sharpness: Float, _ eccentricity: Float, from source: any MTLTexture, into target: any MTLTexture
    ) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        let stretch = 1 + eccentricity
        try ImageGPU.require(
            radius.isFinite && radius >= 0 && uniformity.isFinite && (0...2_730).contains(uniformity) && sharpness.isFinite && sharpness >= 0 && stretch.isFinite && stretch > 0
                && radius * max(stretch, 1 / stretch) <= 16_384, "Kuwahara sectors", "Radius and stretch must create a finite ellipse, with nonnegative sharpness and a representable smoothing kernel")
        let tensor = try ImageGPU.surface(target)
        let scharr = try ImageConvolution(size: SIMD2(3, 3), weights: [3, 0, -3, 10, 0, -10, 3, 0, -3].map { Float($0) / 32 })
        let gradients = try ImageConvolution.sweep("convolution_tensor_tiled", scharr.window, weights: scharr.weights + scharr.transposed.weights, tiled: true, from: source, into: tensor)
        let smoothing: (passes: [Pass], tensor: any MTLTexture) =
            switch uniformity {
            case 0: ([], tensor)
            default: try blurred(tensor, sigma: uniformity, through: ImageGPU.surface(target), into: ImageGPU.surface(target))
            }
        let settings = KuwaharaSectorParameters(radius: radius, sharpness: sharpness, eccentricity: eccentricity)
        let resolve = ImageGPU.kernel("kuwahara_sectors", into: target, reading: [source, smoothing.tensor], buffers: [.value(settings), ImageGPU.origin])
        return [gradients] + smoothing.passes + [resolve]
    }

    private static func blurred(
        _ source: any MTLTexture, sigma: Float, through row: any MTLTexture, into target: any MTLTexture
    ) throws(DomainError<MetalPipelineReason>) -> (passes: [Pass], tensor: any MTLTexture) {
        let reach = Int32(ceil(3 * sigma))
        let weights = (-reach...reach).map { tap in
            let t = Float(tap) / sigma
            return exp(-0.5 * t * t)
        }
        let sum = weights.reduce(0, +)
        let sweep = try ImageConvolution(size: SIMD2(2 * reach + 1, 1), weights: weights.map { $0 / sum })
        return ([try sweep.pass(from: source, into: row), try sweep.transposed.pass(from: row, into: target)], target)
    }

    private static func quadrants(_ radius: Int, from source: any MTLTexture, into target: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try ImageGPU.require(radius >= 0 && radius <= 16_384 - max(source.width, source.height), "Kuwahara quadrants", "Radius must be nonnegative and leave room for the four quadrant borders")
        let wide = source.width + radius
        let high = source.height + radius
        let rowMeans = try ImageGPU.surface(target, width: wide)
        let wideSquares = try ImageGPU.surface(target, width: wide)
        let means = try ImageGPU.surface(target, width: wide, height: high)
        let squares = try ImageGPU.surface(target, width: wide, height: high)
        let reach = Int32(radius)
        let row = Pass(
            "box_moments",
            bindings: ImageGPU.bindings([rowMeans, wideSquares, source, source], buffers: [.value(BoxMomentsParameters(reach: reach, across: 1, down: 0, squareValues: 1)), ImageGPU.origin]),
            library: .rendering)
        let col = Pass(
            "box_moments",
            bindings: ImageGPU.bindings([means, squares, rowMeans, wideSquares], buffers: [.value(BoxMomentsParameters(reach: reach, across: 0, down: 1, squareValues: 0)), ImageGPU.origin]),
            library: .rendering)
        let choose = ImageGPU.kernel("kuwahara_quadrants", into: target, reading: [means, squares], buffers: [.value(KuwaharaQuadrantParameters(reach: reach))])
        return [row, col, choose]
    }
}
