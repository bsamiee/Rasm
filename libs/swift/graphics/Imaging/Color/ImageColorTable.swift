@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageColorTable: Sendable {
    public let count: Int
    public let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) {
        let width = rowWidth ?? min(samples.count, device.maximumTexture2DExtent)
        try RenderingError.require(width > 0 && width <= samples.count, .parameters)
        let (rows, remainder) = samples.count.quotientAndRemainder(dividingBy: width)
        let (height, most) = (rows + (remainder == 0 ? 0 : 1), device.maximumTexture2DExtent)
        try RenderingError.require(max(width, height) <= most, .capacity(max(width, height), limit: most))
        let target = try device.texture(width: width, height: height, storage: .shared, usage: .shaderRead)
        let bytesPerRow = width * MemoryLayout<SIMD4<Float>>.stride
        func write(_ pixels: Span<SIMD4<Float>>, at row: Int) {
            let region = MTLRegionMake2D(0, row, width, pixels.count / width)
            pixels.withUnsafeBytes { bytes in unsafe target.replace(region: region, mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: bytesPerRow) }
        }
        write(samples.span.extracting(first: rows * width), at: 0)
        let tails = remainder == 0 ? [] : [samples.suffix(remainder) + repeatElement(SIMD4<Float>.zero, count: width - remainder)]
        tails.forEach { tail in write(tail.span, at: rows) }
        (count, texture) = (samples.count, target)
    }
}
