internal import Accelerate
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Encoding
internal import Foundation
public import Rendering

// --- [VALUES] --------------------------------------------------------------------------

private let rec709 = vImage_ARGBToYpCbCrMatrix.itu_R_709_2

// --- [TYPES] ---------------------------------------------------------------------------

private struct RGBByteLayout {
    let weights: SIMD4<Float>
    let comparisonMask: UInt32

    init?(image: CGImage) {
        let info = image.bitmapInfo
        let alpha = info.alpha
        switch (image.bitsPerComponent, image.bitsPerPixel, info.component, info.pixelFormat, image.colorSpace?.model ?? .unknown, unsafe image.decode) {
        case (8, 32, .integer, .packed, .rgb, nil):
            let kernel: SIMD4<Float>
            let mask: UInt32
            switch alpha {
            case .premultipliedFirst, .noneSkipFirst: (kernel, mask) = (SIMD4(0, rec709.R_Yp, rec709.G_Yp, rec709.B_Yp), alpha == .noneSkipFirst ? 0x00FF_FFFF : .max)
            case .premultipliedLast, .noneSkipLast: (kernel, mask) = (SIMD4(rec709.R_Yp, rec709.G_Yp, rec709.B_Yp, 0), alpha == .noneSkipLast ? 0xFFFF_FF00 : .max)
            default: return nil
            }
            switch info.byteOrder {
            case .orderDefault, .order32Big: (weights, comparisonMask) = (kernel / Float(UInt8.max), UInt32(bigEndian: mask))
            case .order32Little: (weights, comparisonMask) = (SIMD4(kernel.w, kernel.z, kernel.y, kernel.x) / Float(UInt8.max), UInt32(littleEndian: mask))
            default: return nil
            }
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    private func withPixelBytes<Value>(_ body: (RawSpan) -> Value?) -> Value? {
        let rowBytes = Int128(width) * Int128(MemoryLayout<UInt32>.stride)
        switch Int(exactly: Int128(height - 1) * Int128(bytesPerRow) + rowBytes) {
        case let required? where bytesPerRow >= rowBytes && utType == nil:
            return (dataProvider?.data as Data?).flatMap { pixels in pixels.count >= required && Int128(pixels.count) <= Int128(height) * Int128(bytesPerRow) ? body(pixels.bytes) : nil }
        default: return nil
        }
    }

    // --- [SCALING]

    public func scaled(longestSide: Int, in topLeftRegion: CGRect? = nil, using context: CIContext? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> CGImage {
        try RenderingError.checkCancellation()
        try RenderingError.require(min(width, height, longestSide) > 0, .parameters)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let region = topLeftRegion.map { $0.hasFinitePixels ? bounds.intersection($0).integral : .null } ?? bounds
        try RenderingError.require(region.hasFinitePixels, .region)
        switch max(region.width, region.height) {
        case ...CGFloat(longestSide): return try region == bounds ? self : RenderingError.require(cropping(to: region), or: .renderFailed(nil))
        default:
            let space = colorSpace?.base
            let output = space?.model == .rgb || space?.model == .monochrome ? space : nil
            let image = try await RasterRevision(self).preview(longestSide: longestSide, in: region, colorSpace: output, context: context, within: memory)
            return try contentHeadroom > 1 ? RenderingError.require(CGImageCreateCopyWithContentHeadroom(contentHeadroom, image), or: .renderFailed(nil)) : image
        }
    }

    // --- [COMPARISON]

    @concurrent public func drew(after first: CGImage, _ second: CGImage, using context: CIContext? = nil) async throws(RenderingError) -> Bool {
        try RenderingError.checkCancellation()
        switch (first.width, first.height, second.width, second.height, self === second) {
        case (width, height, width, height, false) where width > 0 && height > 0:
            switch drewInProvider(after: first, second) {
            case let result?: return result
            case nil: return try await drewWithCoreImage(after: first, second, context: context ?? ImageResources.bitmapContext(for: .rgba32Float))
            }
        case (width, height, width, height, _): return false
        default: return true
        }
    }

    private func drewInProvider(after first: CGImage, _ second: CGImage) -> Bool? {
        func matchesLayout(_ image: CGImage) -> Bool {
            image.bitmapInfo == bitmapInfo && image.colorSpace == colorSpace && image.contentHeadroom == contentHeadroom && image.bitsPerComponent == bitsPerComponent
                && image.bitsPerPixel == bitsPerPixel && (unsafe image.decode == nil)
        }
        let compatible = matchesLayout(first) && matchesLayout(second)
        let layout = compatible ? RGBByteLayout(image: self) : nil
        return layout.flatMap { layout in
            first.withPixelBytes { before in
                second.withPixelBytes { reference in
                    withPixelBytes { current in
                        let lanes = SIMD8<UInt32>.scalarCount
                        let vectorMask = SIMD8<UInt32>(repeating: layout.comparisonMask)
                        return (0..<height).contains { row in
                            let startA = row &* first.bytesPerRow
                            let startB = row &* second.bytesPerRow
                            let startC = row &* bytesPerRow
                            switch width {
                            case ..<lanes:
                                return (0..<width).contains { column in
                                    let offset = column &* MemoryLayout<UInt32>.stride
                                    let a = before.load(fromByteOffset: startA &+ offset, as: UInt32.self)
                                    let b = reference.load(fromByteOffset: startB &+ offset, as: UInt32.self)
                                    let c = current.load(fromByteOffset: startC &+ offset, as: UInt32.self)
                                    return (b ^ c) & layout.comparisonMask != 0 && (a ^ b) & layout.comparisonMask == 0
                                }
                            default:
                                return stride(from: 0, to: width, by: lanes).contains { column in
                                    let offset = min(column, width - lanes) &* MemoryLayout<UInt32>.stride
                                    let b = reference.load(fromByteOffset: startB &+ offset, as: SIMD8<UInt32>.self)
                                    let c = current.load(fromByteOffset: startC &+ offset, as: SIMD8<UInt32>.self)
                                    let changed = ((b ^ c) & vectorMask) .!= .zero
                                    return any(changed) && any(changed .& (((before.load(fromByteOffset: startA &+ offset, as: SIMD8<UInt32>.self) ^ b) & vectorMask) .== .zero))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func drewWithCoreImage(after first: CGImage, _ second: CGImage, context: CIContext) async throws(RenderingError) -> Bool {
        let (before, reference, current) = (CIImage(cgImage: first), CIImage(cgImage: second), CIImage(cgImage: self))
        let strip = try PixelBudget.memory.strip(width: width, height: height, layout: .rgba32Float, base: nil, maximum: nil)
        let stripHeight = strip.bytes / strip.row
        return try await RenderingError.bridging(as: RenderingError.renderFailed) {
            try await stride(from: 0, to: height, by: stripHeight).async.contains { y in
                try RenderingError.checkCancellation()
                let bounds = CGRect(x: 0, y: y, width: width, height: min(stripHeight, height - y))
                let (kept, shown) = try await (context.floatPixels(of: reference, in: bounds), context.floatPixels(of: current, in: bounds))
                return try await kept == shown ? false : zip(context.floatPixels(of: before, in: bounds), zip(kept, shown)).contains { old, pair in old == pair.0 && pair.0 != pair.1 }
            }
        }
    }

    // --- [CONTRAST]

    @concurrent public func contrasts(in regions: [CGRect], using context: CIContext? = nil) async throws(RenderingError) -> [Float] {
        try RenderingError.checkCancellation()
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let clipped = regions.map { region in region.hasFinitePixels || region.isInfinite ? bounds.intersection(region).integral : .null }
        let area = clipped.lazy.filter(\.hasFinitePixels).reduce((sum: CGFloat.zero, bounds: CGRect.null)) { coverage, region in
            (coverage.sum + region.width * region.height, coverage.bounds.union(region))
        }
        let layout = area.bounds == bounds && area.sum >= bounds.width * bounds.height ? RGBByteLayout(image: self) : nil
        let result = layout.flatMap { layout in withPixelBytes { pixels in contrasts(in: clipped, pixels: pixels, weights: layout.weights) } }
        return switch (area.sum, result) {
        case (0, _): Array(repeating: 0, count: regions.count)
        case (_, let result?): result
        case (_, nil): try await contrastsWithCoreImage(in: clipped, context: context ?? ImageResources.bitmapContext(for: .rgba32Float))
        }
    }

    private func contrasts(in regions: [CGRect], pixels: RawSpan, weights: SIMD4<Float>) -> [Float] {
        let kernel = Span<Float>(viewing: Span(ofOne: weights).bytes)
        let widest = Int(regions.lazy.filter(\.hasFinitePixels).map(\.width).max() ?? 0)
        return Span<UInt8>(viewing: pixels).withUnsafeBufferPointer { bytes in
            kernel.withUnsafeBufferPointer { filter in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: widest * (kernel.count + 1)) { scratch in
                    regions.map { region in
                        switch region {
                        case let region where region.hasFinitePixels:
                            let columns = Int(region.width)
                            let count = columns * kernel.count
                            var rgba = unsafe UnsafeMutableBufferPointer(rebasing: scratch.prefix(count))
                            var luma = unsafe UnsafeMutableBufferPointer(rebasing: scratch.suffix(columns))
                            let firstByte = Int(region.minX) * kernel.count
                            let rows = (height - Int(region.maxY))..<(height - Int(region.minY))
                            let extrema = rows.reduce((low: Float.infinity, high: -Float.infinity)) { extrema, row in
                                let start = row * bytesPerRow + firstByte
                                unsafe vDSP.convertElements(of: bytes[start..<(start + count)], to: &rgba)
                                unsafe vDSP.downsample(rgba, decimationFactor: kernel.count, filter: filter, result: &luma)
                                return unsafe (min(extrema.low, vDSP.minimum(luma)), max(extrema.high, vDSP.maximum(luma)))
                            }
                            return extrema.high - extrema.low
                        default: return 0
                        }
                    }
                }
            }
        }
    }

    private func contrastsWithCoreImage(in regions: [CGRect], context: CIContext) async throws(RenderingError) -> [Float] {
        let weights = CIVector(x: CGFloat(rec709.R_Yp), y: CGFloat(rec709.G_Yp), z: CGFloat(rec709.B_Yp), w: 0)
        let matrix = CIFilter.colorMatrix()
        let options: [CIImageOption: Any] = colorSpace?.model == .rgb ? [.colorSpace: NSNull()] : [:]
        matrix.inputImage = CIImage(cgImage: self, options: options)
        matrix.rVector = weights
        let luminance = try RenderingError.require(matrix.outputImage, or: .renderFailed(nil))
        return try await regions.concurrentMap { region throws(RenderingError) in
            switch region {
            case _ where region.hasFinitePixels:
                let range = CIFilter.areaMinMaxRed()
                range.inputImage = luminance
                range.extent = region
                let output = try RenderingError.require(range.outputImage, or: .renderFailed(nil))
                let samples = try await context.floatPixels(of: output, in: output.extent)
                let pixel = try RenderingError.require(samples.first, or: .renderFailed(nil))
                return pixel.y - pixel.x
            default: return 0
            }
        }
    }
}
