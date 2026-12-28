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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageCorrelation {
    public func plan(of picture: any MTLTexture, into answer: any MTLTexture) -> Pass.Plan {
        let (records, weights) = (filters.map(\.record), filters.flatMap(\.weights))
        return Pass.Plan(reading: [imaging_correlation_role.picture: .texture(picture)], writing: [.answer: .texture(answer)], library: .imaging) {
            [joining, gain, across, down] request, storage, size, refusal in
            records.withUnsafeBufferPointer { records in
                weights.withUnsafeBufferPointer { weights in
                    let correlation = unsafe imaging_correlation(
                        filters: records.baseAddress.unsafelyUnwrapped, filter_count: records.count, weights: weights.baseAddress.unsafelyUnwrapped, weight_count: weights.count, joining: joining,
                        gain: gain, across: across, down: down)
                    return withUnsafePointer(to: correlation) { correlation in unsafe imaging_correlation_plan(correlation, request, storage, size, refusal) }
                }
            }
        }
    }
}

extension imaging_detail {
    public init(isDenoised: Bool = false) { self.init(denoised: isDenoised ? 1 : 0, origin: .init(), whole: .init()) }

    public func plan(of picture: any MTLTexture, from reference: any MTLTexture, to estimate: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_detail_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .reference: .texture(reference), .estimate: .texture(estimate)]
        return Pass.Plan(unsafe imaging_detail_plan, self, reading: reading, writing: [.restored: .texture(restored)], library: .imaging)
    }
}

extension Adaptive_sharpen_parameters {
    public init(luminance: SIMD3<Float>, amount: Float = 0.5, radius: Float = 1, contrast: ClosedRange<Float> = 0.2...0.85) {
        self.init(light: .init(luminance), amount: amount, radius: radius, onset: contrast.lowerBound, ceiling: contrast.upperBound)
    }

    public func plan(of picture: any MTLTexture, into sharp: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_sharpening_plan, self, reading: [imaging_sharpening_role.picture: .texture(picture)], writing: [.sharp: .texture(sharp)], library: .imaging)
    }
}
