public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_distance_transform {
    public init(
        threshold: Float = 0, first: UInt32, second: UInt32 = 0, complement: Bool = false, antialiased isAntialiased: Bool = false, over domain: imaging_relief_domain = .init(texelSize: SIMD2(1, 1))
    ) {
        self.init(
            threshold: threshold, first: first, second: second, complement: complement ? 1 : 0, across: domain.across, down: domain.down, texel_size: domain.texel_size,
            antialiased: isAntialiased ? 1 : 0, continuations: 0)
    }

    public static func edge(of channel: UInt32, above threshold: Float = 0.5, antialiased isAntialiased: Bool = true, over domain: imaging_relief_domain = .init(texelSize: SIMD2(1, 1))) -> Self {
        Self(threshold: threshold, first: 1 << channel, second: 1 << channel, complement: true, antialiased: isAntialiased, over: domain)
    }

    public func plan(
        of mask: any MTLTexture, covered: (any MTLTexture)? = nil, charts: (any MTLTexture)? = nil, positions: (any MTLTexture)? = nil, continuing rows: [imaging_continuation] = [],
        sites: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil
    ) -> Pass.Plan {
        let pictures: [imaging_distance_role: (any MTLTexture)?] = [.mask: mask, .coverage: covered, .charts: charts, .positions: positions]
        let reading = pictures.mapValues { texture in texture.map { Pass.Plan.Resource.texture($0) } }.merging([.continuations: rows.isEmpty ? nil : .array(rows)]) { held, _ in held }
        let writing = [imaging_distance_role.sites: sites, .field: field].compactMapValues { texture in texture.map { texture in Pass.Plan.Resource.texture(texture) } }
        var record = self
        record.continuations = UInt32(rows.count)
        return Pass.Plan(unsafe imaging_distance_plan, record, reading: reading, writing: writing, library: .imaging)
    }
}
