public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_distance_transform {
    public init(threshold: Float = 0, first: UInt32, second: UInt32 = 0, complement: Bool = false) {
        self.init(threshold: threshold, first: first, second: second, complement: complement ? 1 : 0, across: .clamp, down: .clamp, texel_size: .init(x: 1, y: 1))
    }

    public static func edge(of channel: UInt32, above threshold: Float) -> Self { Self(threshold: threshold, first: 1 << channel, second: 1 << channel, complement: true) }

    public func plan(of mask: any MTLTexture, sites: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil) -> Pass.Plan {
        let writing = [imaging_distance_role.sites: sites, .field: field].compactMapValues { texture in texture.map { texture in Pass.Plan.Resource.texture(texture) } }
        return Pass.Plan(unsafe imaging_distance_plan, self, reading: [.mask: .texture(mask)], writing: writing, library: .imaging)
    }
}
