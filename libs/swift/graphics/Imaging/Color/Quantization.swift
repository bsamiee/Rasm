public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ErrorDiffusion: Equatable, Sendable {
    fileprivate let weights: [Float]
    fileprivate let columns: Int
    fileprivate let offset: Int32

    public init(_ rows: [[Float]], offset: Int32) throws(RenderingError) {
        let columns = rows.first?.count ?? 0
        try RenderingError.require(columns > 0 && rows.allSatisfy { row in row.count == columns }, .parameters)
        self.weights = rows.flatMap(\.self)
        self.columns = columns
        self.offset = offset
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Code_curve {
    public static let linear = Self(kind: .code_curve_code_power, exponent: 1, offset: 0)
    public static let sRGB = Self(kind: .code_curve_code_power, exponent: 2.4, offset: 0.055)
}

extension Dither_parameters {
    public init(_ source: Threshold_code, period: UInt32 = 0, frames: UInt32 = 1, doublings: UInt32 = 3, cell: Float = 1) {
        self.init(thresholds: .init(), weights: .init(), offset: 0, period: period, frames: frames, doublings: doublings, source: source, cell: cell)
    }
}

extension Quantized {
    public func plan(
        of scene: any MTLTexture, palette: (any MTLTexture)? = nil, thresholds: (any MTLTexture)? = nil, making mask: (side: UInt32, values: imaging_noise_mask)? = nil,
        passing errors: ErrorDiffusion? = nil, into picture: any MTLTexture
    ) -> Pass.Plan {
        let rounding = with { record in record.dither.offset = errors?.offset ?? record.dither.offset }
        let weights = errors?.weights ?? []
        let reading: [imaging_dither_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .palette: palette.map { .texture($0) }, .thresholds: thresholds.map { .texture($0) }]
        return Pass.Plan(reading: reading, writing: [.picture: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            unsafe weights.withUnsafeBufferPointer { weights in
                unsafe withUnsafePointer(
                    to: imaging_dither(
                        rounding: rounding, weights: weights.baseAddress, weight_count: weights.count, columns: UInt32(errors?.columns ?? 0), mask_side: mask?.side ?? 0, mask: mask?.values ?? .init())
                ) { dither in unsafe imaging_dither_plan(dither, request, storage, size, refusal) }
            }
        }
    }
}

extension imaging_noise_mask {
    public func plan(ordering ranks: (any MTLTexture)? = nil, into mask: any MTLTexture) -> Pass.Plan {
        Pass.Plan(imaging_noise_mask_plan, self, reading: [imaging_noise_mask_role.ranks: ranks.map { .texture($0) }], writing: [.mask: .texture(mask)], library: .imaging)
    }
}
