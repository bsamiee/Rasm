public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_dither_thresholds {
    public init(_ source: imaging_threshold, period: UInt32 = 0, frames: UInt32 = 1, doublings: UInt32 = 3, cell: Float = 1) {
        self.init(thresholds: .init(), period: period, frames: frames, doublings: doublings, source: source, cell: cell, origin: .init())
    }
}

extension imaging_error_diffusion {
    public init(_ rows: [[Float]], offset: UInt32, jitter: Float = 0, clustering: Float = 0, seed: UInt32 = 0) throws(RenderingError) {
        let (columns, shares) = (rows.first?.count ?? 0, rows.flatMap(\.self))
        self.init()
        try RenderingError.require(rows.allSatisfy { row in row.count == columns } && shares.count * MemoryLayout<Float>.stride <= MemoryLayout.size(ofValue: weights), .parameters)
        withUnsafeMutableBytes(of: &weights) { held in shares.withUnsafeBytes { bytes in unsafe held.copyMemory(from: bytes) } }
        (self.columns, self.offset, self.jitter, self.clustering, self.seed) = (UInt32(columns), offset, jitter, clustering, seed)
    }
}

extension imaging_quantized {
    public func plan(
        of scene: any MTLTexture, palette: (any MTLTexture)? = nil, thresholds: (any MTLTexture)? = nil, making mask: (side: UInt32, values: imaging_noise_mask)? = nil,
        passing errors: imaging_error_diffusion = .init(), into picture: any MTLTexture
    ) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_dither_plan, imaging_dither(rounding: self, errors: errors, mask: mask?.values ?? .init(), mask_side: mask?.side ?? 0),
            reading: [imaging_dither_role.scene: .texture(scene), .palette: palette.map { .texture($0) }, .thresholds: thresholds.map { .texture($0) }], writing: [.picture: .texture(picture)],
            library: .imaging)
    }
}

extension imaging_noise_mask {
    public func plan(ordering ranks: (any MTLTexture)? = nil, into mask: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_noise_mask_plan, self, reading: [imaging_noise_mask_role.ranks: ranks.map { .texture($0) }], writing: [.mask: .texture(mask)], library: .imaging)
    }
}
