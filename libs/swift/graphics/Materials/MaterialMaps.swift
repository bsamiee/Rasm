public import MaterialsLayout
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialMaps: Equatable, Sendable {
    public static let allRows = prefixMask(Int(material_texel_rows))

    public let uniform: material_texel
    public let rows: (any MTLTexture)?
    public let rowMask: UInt64
    public let extent: SIMD2<Float>

    public init(uniform: material_texel, extent: SIMD2<Float> = .zero) {
        self.uniform = uniform
        rows = nil
        rowMask = 0
        self.extent = extent
    }

    public init(rows: any MTLTexture, texel: Float, rowMask: UInt64? = nil, uniform: material_texel = material_texel_unformed()) {
        self.uniform = uniform
        self.rows = rows
        self.rowMask = rowMask ?? Self.prefixMask(rows.arrayLength)
        extent = SIMD2(Float(rows.width), Float(rows.height)) * texel
    }

    public static func == (one: Self, other: Self) -> Bool { identical(one.uniform, other.uniform) && one.rows === other.rows && one.rowMask == other.rowMask && one.extent == other.extent }

    static func surface(including properties: [material_property]) -> UInt64 {
        let surface = prefixMask(shading_surface_tile_slope / SIMD4<Float>.scalarCount)
        return properties.reduce(surface) { mask, property in mask | (1 << (Int(property.rawValue) / SIMD4<Float>.scalarCount)) }
    }

    static func rows(in mask: UInt64) -> [Int] { (0..<Int(material_texel_rows)).filter { row in mask & (1 << row) != 0 } }

    private static func prefixMask(_ count: Int) -> UInt64 { UInt64.max >> max(0, UInt64.bitWidth - count) }
}
