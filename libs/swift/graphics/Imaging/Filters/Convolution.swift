internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageConvolution: Sendable {
    public let size: SIMD2<Int32>
    public let origin: SIMD2<Int32>
    public let across: metal_wrap_mode_code
    public let down: metal_wrap_mode_code
    public let weights: [Float]

    public init(size: SIMD2<Int32>, weights: [Float], origin: SIMD2<Int32>? = nil, across: metal_wrap_mode_code = .clamp, down: metal_wrap_mode_code = .clamp) throws(RenderingError) {
        try RenderingError.require(size.x > 0 && size.y > 0 && Int(size.x) * Int(size.y) == weights.count && weights.allSatisfy(\.isFinite), .parameters)
        self.size = size
        self.origin = origin ?? SIMD2(-(size.x / 2), -(size.y / 2))
        self.across = across
        self.down = down
        self.weights = weights
    }

    private init(window: SIMD2<Int32>, origin: SIMD2<Int32>, across: metal_wrap_mode_code, down: metal_wrap_mode_code, weights: [Float]) {
        self.size = window
        self.origin = origin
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

    var window: Convolution { Convolution(width: UInt32(size.x), height: UInt32(size.y), origin_x: origin.x, origin_y: origin.y, across: across, down: down) }

    var tile: MTLSize? {
        let (width, height) = size.x == 1 && size.y > 1 ? (8, 32) : (32, 8)
        let capacity = Int(convolution_tile_bytes) / MemoryLayout<SIMD4<Float>>.stride
        return (width + Int(size.x) - 1) * (height + Int(size.y) - 1) <= capacity ? MTLSize(width: width, height: height, depth: 1) : nil
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try sweep(weights: target.device.buffer(copying: weights.span), into: target, reading: source)]
    }

    func sweep(weights: any MTLBuffer, into target: any MTLTexture, reading source: any MTLTexture, function: String? = nil, parameters: Pass.Argument? = nil) throws(RenderingError) -> Pass {
        let taps = Int(size.x) * Int(size.y)
        try ImageGPU.requireDisjoint([source], from: target)
        try RenderingError.require(taps <= Convolution.tapLimit, .capacity(taps, limit: Convolution.tapLimit))
        try ImageGPU.requireWork(weights.length / MemoryLayout<Float>.stride, into: target)
        try RenderingError.require(Int(origin.x) + target.width + Int(size.x) - 1 <= Int(Int32.max) && Int(origin.y) + target.height + Int(size.y) - 1 <= Int(Int32.max), .parameters)
        let group = tile
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return ImageGPU.kernel(
            function ?? "imaging_correlation", into: target, reading: [source], buffers: [parameters ?? .value(window), nil, .buffer(weights)], grid: .threads(extent, threadsPerThreadgroup: group))
    }

    static func sharingWindow(_ filters: [Self]) -> [Self] {
        let low = filters.reduce(SIMD2(repeating: Int32.max)) { held, filter in pointwiseMin(held, filter.origin) }
        let high = filters.reduce(SIMD2(repeating: Int32.min)) { held, filter in pointwiseMax(held, filter.origin &+ filter.size) }
        return filters.map { filter in filter.laid(in: high &- low, from: low) }
    }

    private func laid(in window: SIMD2<Int32>, from corner: SIMD2<Int32>) -> Self {
        let first = origin &- corner
        let taps = (0..<window.y).flatMap { row in (0..<window.x).map { column in SIMD2(column, row) &- first } }
        let laid = taps.map { tap in all(tap .>= 0) && all(tap .< size) ? weights[Int(tap.y) * Int(size.x) + Int(tap.x)] : 0 }
        return Self(window: window, origin: corner, across: across, down: down, weights: laid)
    }

    package static func gaussianWeights(sigma: Double, reach: Int) -> [Float] {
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

    static func smooth(_ sigma: Double, in image: any MTLTexture, border: metal_wrap_mode_code = .clamp) throws(RenderingError) -> [Pass] {
        try RenderingError.require(sigma.isFinite && sigma >= 0, .parameters)
        let halvings = border == .clamp ? halvings(for: sigma, in: image) : 0
        let reduced: (passes: [Pass], texture: any MTLTexture) = halvings > 0 ? try ImagePyramid.level(halvings, of: image, reduction: .average, format: image.pixelFormat) : ([], image)
        func weights(_ extent: Int, _ held: Int) throws(RenderingError) -> [Float] {
            let scale = Double(extent) / Double(held)
            let resampling = halvings > 0 ? (5 * scale * scale - 1) / 12 : 0
            let spread = max(0, sigma * sigma - resampling).squareRoot() / scale
            try RenderingError.require(spread <= Double((Convolution.tapLimit - 1) / 6), .parameters)
            return gaussianWeights(sigma: spread, reach: Int(ceil(3 * spread)))
        }
        switch sigma {
        case 0: return []
        default:
            let scratch = try ImageGPU.surface(reduced.texture, format: image.pixelFormat)
            let row = try weights(image.width, reduced.texture.width)
            let column = try weights(image.height, reduced.texture.height)
            let across = try Self(size: SIMD2(Int32(row.count), 1), weights: row, across: border, down: border)
            let down = try Self(size: SIMD2(1, Int32(column.count)), weights: column, across: border, down: border)
            let enlarged = halvings > 0 ? [ImageGPU.kernel("imaging_cubic_upsample", into: image, reading: [reduced.texture])] : []
            return try reduced.passes + across.passes(from: reduced.texture, into: scratch) + down.passes(from: scratch, into: reduced.texture) + enlarged
        }
    }

    public static func restoringDetail(
        of source: any MTLTexture, from reference: any MTLTexture, to estimate: any MTLTexture, into target: any MTLTexture, isDenoised: Bool = false
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [reference, estimate])
        return [
            Pass(
                "imaging_residual_restored", bindings: Pass.bindings([target, source, reference, estimate]), library: .imaging,
                constants: [Int(residual_constant_denoised): .uint32(isDenoised ? 1 : 0)])
        ]
    }

    public static func adaptiveSharpen(
        _ source: any MTLTexture, into target: any MTLTexture, luminance: SIMD3<Float>, amount: Float = 0.5, radius: Float = 1, contrast: ClosedRange<Float> = 0.2...0.85
    ) throws(RenderingError) -> [Pass] {
        try Adaptive_sharpen_parameters(light: .init(luminance), amount: amount, radius: radius, onset: contrast.lowerBound, ceiling: contrast.upperBound)
            .passes(from: source, into: target)
    }
}

extension Adaptive_sharpen_parameters: SingleImageKernel {
    public static let function = "imaging_sharpen"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require([light.rgb.x, light.rgb.y, light.rgb.z, amount, radius, onset, ceiling].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
    }
}
