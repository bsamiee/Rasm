public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageCorrelation: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Filter: Equatable, Sendable {
        public var size: SIMD2<Int>
        public var weights: [Float]
        public var first: SIMD2<Int>? = nil

        public var transposed: Self {
            let turned = weights.indices.map { at in weights[at % size.y * size.x + at / size.y] }
            return Self(size: SIMD2(size.y, size.x), weights: turned, first: first.map { corner in SIMD2(corner.y, corner.x) })
        }

        fileprivate var record: imaging_correlation_filter {
            let corner = first ?? SIMD2(-(size.x / 2), -(size.y / 2))
            return .init(width: UInt32(clamping: size.x), height: UInt32(clamping: size.y), left: Int32(clamping: corner.x), top: Int32(clamping: corner.y))
        }
    }

    public var filters: [Filter]
    public var joining: imaging_correlation_joining = .sum
    public var gain: Float = 1
    public var across: metal_wrap_mode_code = .clamp
    public var down: metal_wrap_mode_code = .clamp
}

public enum ImageDetail {
    public static func restored(
        of source: any MTLTexture, from reference: any MTLTexture, to estimate: any MTLTexture, into target: any MTLTexture, isDenoised: Bool = false
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [reference, estimate])
        return [
            Pass(
                "imaging_residual_restored", bindings: Pass.bindings([target, source, reference, estimate]), library: .imaging,
                constants: [Int(residual_constant_denoised): .uint32(isDenoised ? 1 : 0)])
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageCorrelation {
    public func plan(of picture: any MTLTexture, into answer: any MTLTexture) -> Pass.Plan {
        let (records, weights) = (filters.map(\.record), filters.flatMap(\.weights))
        return Pass.Plan(reading: [imaging_correlation_role.picture: .texture(picture)], writing: [.answer: .texture(answer)], library: .imaging) { [joining, gain, across, down] request, storage, size, refusal in
            unsafe records.withUnsafeBufferPointer { records in
                unsafe weights.withUnsafeBufferPointer { weights in
                    let correlation = unsafe imaging_correlation(
                        filters: records.baseAddress.unsafelyUnwrapped, filter_count: records.count, weights: weights.baseAddress.unsafelyUnwrapped, weight_count: weights.count, joining: joining, gain: gain,
                        across: across, down: down)
                    return unsafe withUnsafePointer(to: correlation) { correlation in unsafe imaging_correlation_plan(correlation, request, storage, size, refusal) }
                }
            }
        }
    }
}

extension Adaptive_sharpen_parameters: SingleImageKernel {
    public static let function = "imaging_sharpen"

    public init(luminance: SIMD3<Float>, amount: Float = 0.5, radius: Float = 1, contrast: ClosedRange<Float> = 0.2...0.85) {
        self.init(light: .init(luminance), amount: amount, radius: radius, onset: contrast.lowerBound, ceiling: contrast.upperBound)
    }

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require([light.rgb.x, light.rgb.y, light.rgb.z, amount, radius, onset, ceiling].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
    }
}
