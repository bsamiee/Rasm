public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct FilmTable: Equatable, Sendable {
    public static let extent = MTLSize(width: Int(imaging_film_table_width), height: Int(imaging_film_table_height), depth: 1)

    let samples: [SIMD4<Float>]
    public var texels: Data { samples.withUnsafeBytes { bytes in unsafe Data(bytes) } }

    public init(table: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(table.pixelFormat == .rgba32Float && table.width == Self.extent.width && table.height == Self.extent.height, .pixelFormat(.rgba32Float))
        samples = try table.texels(SIMD4<Float>.self)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.samples.isTriviallyIdentical(to: rhs.samples) || lhs.samples.withUnsafeBytes { left in rhs.samples.withUnsafeBytes { right in unsafe left.elementsEqual(right) } }
    }

    public static func developed(_ process: imaging_film_process, into table: any MTLTexture) -> Pass {
        .plan(Pass.Plan(unsafe imaging_film_table_plan, process, writing: [imaging_film_role.table: .texture(table)], library: .imaging))
    }
}
