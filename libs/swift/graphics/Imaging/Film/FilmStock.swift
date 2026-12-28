public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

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

    public static func developed(_ process: Film_tables, measured stocks: [Film_stock] = [], into table: any MTLTexture) throws(RenderingError) -> Pass {
        try requireTable(table)
        return ImageGPU.kernel("imaging_film_table", into: table, reading: [], buffers: [try settings(for: process, measured: stocks)])
    }

    public static func captured(_ slices: any MTLTexture, as exposure: Film_exposure, beside held: (any MTLTexture)? = nil, on table: any MTLTexture, into layers: any MTLTexture) throws(RenderingError)
        -> Pass
    {
        try requireTable(table)
        try RenderingError.require(exposure.light == .reflectance || exposure.light == .radiance, .parameters)
        try RenderingError.require(slices.textureType == .type2DArray, .textureType(.type2DArray))
        try RenderingError.require(layers.textureType == .type2D, .textureType(.type2D))
        try RenderingError.require(slices.device === layers.device, .sameDevice)
        try ImageGPU.requireDisjoint([slices] + [held].compactMap(\.self), from: layers)
        return ImageGPU.kernel("imaging_film_exposure", into: layers, reading: [nil, slices, held, table], buffers: [.value(exposure)])
    }

    private static func settings(for process: Film_tables, measured stocks: [Film_stock]) throws(RenderingError) -> Pass.Argument {
        let measured: [film_stock_code] = [process.camera.stock, process.print.stock].filter { $0 == .measured }
        try RenderingError.require(measured.count == stocks.count, .parameters)
        let record: [UInt8] = withUnsafeBytes(of: process) { unsafe Array($0) }
        let layers: [UInt8] = stocks.withUnsafeBytes { unsafe Array($0) }
        return .bytes(record + layers)
    }

    static func requireTable(_ table: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(table.pixelFormat == .rgba32Float && table.width == extent.width && table.height == extent.height, .pixelFormat(.rgba32Float))
    }
}

// --- [LAMP]

extension Flicker_stops {
    public func drawn(into texel: any MTLTexture) -> Pass { ImageGPU.kernel("flicker_stops", into: texel, reading: [], buffers: [.bytes(withUnsafeBytes(of: self) { unsafe Array($0) })]) }
}
