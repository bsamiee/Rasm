public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct FilmTable: Equatable, Sendable {
    public static let extent = MTLSize(width: Int(imaging_film_table_width), height: Int(imaging_film_table_height), depth: 1)

    public let texels: Data

    public init(table: any MTLTexture) throws(RenderingError) {
        try Self.requireTable(table)
        texels = try table.rgba32FloatTexels().withUnsafeBytes { bytes in unsafe Data(bytes) }
    }

    public static func developed(_ process: imaging_film_process, into table: any MTLTexture) -> Pass {
        .plan(Pass.Plan(unsafe imaging_film_table_plan, process, writing: [imaging_film_role.table: .texture(table)], library: .imaging))
    }

    static func requireTable(_ table: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(table.pixelFormat == .rgba32Float && table.width == extent.width && table.height == extent.height, .pixelFormat(.rgba32Float))
    }
}
