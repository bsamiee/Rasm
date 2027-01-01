public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageCorrelation: Equatable, Sendable {
    public struct Filter: Equatable, Sendable {
        public let size: SIMD2<Int>
        public let weights: [Float]
        public let first: SIMD2<Int>

        public init(size: SIMD2<Int>, weights: [Float], first: SIMD2<Int>? = nil) throws(RenderingError) {
            let (most, reach) = (Int(imaging_correlation.tap_limit), Int(Int16.max))
            let corner = first ?? SIMD2(-(size.x / 2), -(size.y / 2))
            try RenderingError.require(size.min() > 0 && size.max() <= most && corner.min() >= -reach && corner.max() <= reach && weights.count == size.x * size.y, .parameters)
            self.init(size, weights, corner)
        }

        private init(_ size: SIMD2<Int>, _ weights: [Float], _ first: SIMD2<Int>) { (self.size, self.weights, self.first) = (size, weights, first) }

        public var transposed: Self {
            let turned = weights.indices.map { at in weights[at % size.y * size.x + at / size.y] }
            return Self(SIMD2(size.y, size.x), turned, SIMD2(first.y, first.x))
        }

        fileprivate var record: imaging_correlation_filter { .init(width: UInt32(size.x), height: UInt32(size.y), left: Int32(first.x), top: Int32(first.y)) }
    }

    public var filters: [Filter]
    public var joining: imaging_correlation_joining = .sum
    public var gain: Float = 1
    public var across: shading_texture_wrap = .clamp
    public var down: shading_texture_wrap = .clamp
}

extension ImageCorrelation {
    public func plan(of picture: any MTLTexture, into answer: any MTLTexture) -> Pass.Plan {
        let records = filters.map(\.record)
        let weights = filters.count == 1 ? filters[0].weights : filters.flatMap(\.weights)
        return Pass.Plan(reading: [imaging_correlation_role.picture: .texture(picture)], writing: [.answer: .texture(answer)], library: .imaging) {
            [joining, gain, across, down] request, storage, size, refusal in
            @unsafe func apply(_ filters: UnsafePointer<imaging_correlation_filter>, _ values: UnsafePointer<Float>) -> Int {
                var correlation = unsafe imaging_correlation(
                    filters: filters, filter_count: records.count, weights: values, weight_count: weights.count, joining: joining, gain: gain, across: across, down: down)
                return unsafe imaging_correlation_plan(&correlation, request, storage, size, refusal)
            }
            return unsafe apply(records, weights)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_detail {
    public init(isDenoised: Bool = false) { self.init(denoised: isDenoised ? 1 : 0, origin: .init(), whole: .init()) }

    public func plan(of picture: any MTLTexture, from reference: any MTLTexture, to estimate: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_detail_plan, self, sampling: [imaging_detail_role.picture: picture, .reference: reference, .estimate: estimate], writing: [.restored: restored])
    }
}

extension imaging_adaptive_sharpen {
    public init(luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights, amount: Float = 0.5, radius: Float = 1, contrast: ClosedRange<Float> = 0.2...0.85) {
        self.init(light: .init(luminance), amount: amount, radius: radius, onset: contrast.lowerBound, ceiling: contrast.upperBound)
    }

    public func plan(of picture: any MTLTexture, into sharp: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_sharpening_plan, self, sampling: [imaging_sharpening_role.picture: picture], writing: [.sharp: sharp])
    }
}
