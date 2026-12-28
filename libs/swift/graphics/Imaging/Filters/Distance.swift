public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_distance_transform {
    public init(threshold: Float = 0, first: UInt32, second: UInt32 = 0, complement: Bool = false) {
        self.init(
            threshold: threshold, first: first, second: second, complement: complement ? 1 : 0, across: .clamp, down: .clamp, texel_size: .init(x: 1, y: 1))
    }

    public static func edge(of channel: UInt32, above threshold: Float) -> Self { Self(threshold: threshold, first: 1 << channel, second: 1 << channel, complement: true) }

    public func passes(from mask: any MTLTexture, sites: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        let (width, height) = (mask.width, mask.height)
        try RenderingError.require(max(width, height) <= Int(Int16.max), .capacity(max(width, height), limit: Int(Int16.max)))
        try RenderingError.require(threshold.isFinite && first > 0 && (field == nil || second > 0) && texel_size.x > 0 && texel_size.y > 0, .parameters)
        let storage = Pass.Argument.transient(Pass.Transient(bytes: Int(imaging_distance_bytes(self, UInt32(width), UInt32(height))), label: "DistanceTransform"))
        func pass(_ function: String, over texture: any MTLTexture, lines: Int? = nil) -> Pass {
            let grid = lines.map { count in Pass.Grid.threads(MTLSize(width: count, height: Int(imaging_distance_sets(self)), depth: 1)) }
            return Pass(function, bindings: Pass.bindings([texture], buffers: [storage, .value(self)]), library: .rendering, grid: grid)
        }
        let found = [("imaging_distance_sites", sites), ("imaging_distance_field", field)].compactMap { function, target in target.map { texture in (function, texture) } }
        try RenderingError.require(found.allSatisfy { _, texture in texture.width == width && texture.height == height }, .matchingExtent)
        return [pass("imaging_distance_rows", over: mask, lines: height), pass("imaging_distance_columns", over: mask, lines: width)] + found.map { function, texture in pass(function, over: texture) }
    }
}
