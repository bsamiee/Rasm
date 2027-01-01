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
        let columns = rows.first?.count ?? 0
        self.init()
        let most = Int(imaging_dither_palette_limit.weights.rawValue)
        try RenderingError.require(
            Self.refusals(of: Double(columns), at: \.columns).isEmpty && Self.refusals(of: Double(offset), at: \.offset).isEmpty && rows.count <= most / max(columns, 1)
                && rows.allSatisfy { row in row.count == columns }, .parameters)
        let shares = rows.flatMap(\.self)
        _ = try unsafe RecordLayout.copying(shares.span, into: &weights)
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
            sampling: [imaging_dither_role.scene: scene, .palette: palette, .thresholds: thresholds], writing: [.picture: picture])
    }
}

extension imaging_noise_mask {
    public func plan(ordering ranks: (any MTLTexture)? = nil, into mask: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_noise_mask_plan, self, sampling: [imaging_noise_mask_role.ranks: ranks], writing: [.mask: mask])
    }
}
