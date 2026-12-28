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
        try RenderingError.require(table.storageMode == .shared, .parameters)
        let stride = table.width * MemoryLayout<SIMD4<Float>>.stride
        var texels = Data(count: stride * table.height)
        unsafe texels.withUnsafeMutableBytes { bytes in
            unsafe bytes.baseAddress.map { first in unsafe table.getBytes(first, bytesPerRow: stride, from: MTLRegionMake2D(0, 0, table.width, table.height), mipmapLevel: 0) } ?? ()
        }
        self.texels = texels
    }

    public static func developed(_ process: imaging_film_process, into table: any MTLTexture) -> Pass {
        .plan(Pass.Plan(unsafe imaging_film_table_plan, process, writing: [imaging_film_role.table: .texture(table)], library: .imaging))
    }

    static func requireTable(_ table: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(table.pixelFormat == .rgba32Float && table.width == extent.width && table.height == extent.height, .pixelFormat(.rgba32Float))
    }
}
