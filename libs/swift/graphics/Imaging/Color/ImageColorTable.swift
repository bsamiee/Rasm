@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageColorTable: Sendable {
    public let count: Int
    public let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) { try self.init(samples.span, on: device, rowWidth: rowWidth) }

    public init(_ samples: Span<SIMD4<Float>>, on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) {
        let width = rowWidth ?? min(samples.count, device.maximumTexture2DExtent)
        try RenderingError.require(width > 0 && width <= samples.count, .parameters)
        let (rows, remainder) = samples.count.quotientAndRemainder(dividingBy: width)
        count = samples.count
        switch remainder {
        case 0: texture = try device.texture(copying: samples, width: width, height: rows, format: .rgba32Float)
        default:
            let target = try device.texture(width: width, height: rows + 1, storage: .shared, usage: .shaderRead)
            let bytesPerRow = width * MemoryLayout<SIMD4<Float>>.stride
            func write(_ pixels: Span<SIMD4<Float>>, at row: Int) {
                let region = MTLRegionMake2D(0, row, width, pixels.count / width)
                pixels.withUnsafeBytes { bytes in unsafe target.replace(region: region, mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: bytesPerRow) }
            }
            write(samples.extracting(first: rows * width), at: 0)
            withTemporaryAllocation(of: SIMD4<Float>.self, capacity: width) { tail in
                let remaining = samples.extracting(droppingFirst: rows * width)
                remaining.indices.forEach { tail.append(remaining[$0]) }
                tail.append(repeating: .zero, count: width - remainder)
                write(tail.span, at: rows)
            }
            texture = target
        }
    }
}
