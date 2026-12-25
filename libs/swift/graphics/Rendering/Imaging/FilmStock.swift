public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct FilmStock: Equatable, Sendable {
    public static let extent = MTLSize(width: Int(film_table_width), height: Int(film_table_height), depth: 1)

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

    public static func developed(_ process: FilmProcess, measured stocks: [MeasuredFilm] = [], into table: any MTLTexture) throws(RenderingError) -> Pass {
        try requireTable(table)
        let measured: [FilmStockCode] = [process.camera, process.print].filter { $0 == .measured }
        try RenderingError.require(measured.count == stocks.count, .parameters)
        let record: [UInt8] = withUnsafeBytes(of: process) { unsafe Array($0) }
        let layers: [UInt8] = stocks.withUnsafeBytes { unsafe Array($0) }
        return ImageGPU.kernel("film_tables", into: table, reading: [], buffers: [.bytes(record + layers)])
    }

    static func requireTable(_ table: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(table.pixelFormat == .rgba32Float && table.width == extent.width && table.height == extent.height, .pixelFormat(.rgba32Float))
    }
}

// --- [LAMP]

extension FlickerStops {
    public func drawn(into texel: any MTLTexture) -> Pass { ImageGPU.kernel("flicker_stops", into: texel, reading: [], buffers: [.bytes(withUnsafeBytes(of: self) { unsafe Array($0) })]) }
}
