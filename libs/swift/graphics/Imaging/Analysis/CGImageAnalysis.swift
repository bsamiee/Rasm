internal import Accelerate
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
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
            case .first, .premultipliedFirst, .noneSkipFirst: (kernel, mask) = (SIMD4(0, rec709.R_Yp, rec709.G_Yp, rec709.B_Yp), alpha == .noneSkipFirst ? 0x00FF_FFFF : .max)
            case .last, .premultipliedLast, .noneSkipLast: (kernel, mask) = (SIMD4(rec709.R_Yp, rec709.G_Yp, rec709.B_Yp, 0), alpha == .noneSkipLast ? 0xFFFF_FF00 : .max)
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
        case let required? where bytesPerRow >= rowBytes && utType == nil: return (dataProvider?.data as Data?).flatMap { pixels in pixels.count >= required ? body(pixels.bytes) : nil }
        default: return nil
        }
    }

    // --- [SCALING]

    public func scaled(longestSide: Int, using context: CIContext? = nil) async throws(RenderingError) -> CGImage {
        try RenderingError.require(min(width, height, longestSide) > 0, .parameters)
        let space = colorSpace.flatMap { space in space.model == .rgb || space.model == .monochrome ? space : nil }
        return try await longestSide < max(width, height) ? RasterRevision(self).preview(longestSide: longestSide, colorSpace: space, context: context).stating(contentHeadroom) : self
    }

    private func stating(_ headroom: Float) -> CGImage {
        switch (colorSpace, dataProvider) {
        case (let space?, let provider?) where headroom > 1:
            unsafe CGImage(
                headroom: headroom, width: width, height: height, bitsPerComponent: bitsPerComponent, bitsPerPixel: bitsPerPixel, bytesPerRow: bytesPerRow, space: space, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: shouldInterpolate, intent: renderingIntent) ?? self
        default: self
        }
    }

    // --- [COMPARISON]

    public func drew(after first: CGImage, _ second: CGImage, using context: CIContext? = nil) async throws(RenderingError) -> Bool {
        switch (first.width, first.height, second.width, second.height, self === second) {
        case (width, height, width, height, false) where width > 0 && height > 0:
            switch drewInProvider(after: first, second) {
            case let result?: return result
            case nil: return try await drewWithCoreImage(after: first, second, context: context ?? ImageResources.bitmapContext())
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
        let stripHeight = 32
        return try await RenderingError.bridging(as: RenderingError.renderFailed) {
            try await stride(from: 0, to: height, by: stripHeight).async.contains { y in
                let bounds = CGRect(x: 0, y: y, width: width, height: min(stripHeight, height - y))
                let (kept, shown) = try await (context.floatPixels(of: reference, in: bounds), context.floatPixels(of: current, in: bounds))
                return try await kept == shown ? false : zip(context.floatPixels(of: before, in: bounds), zip(kept, shown)).contains { old, pair in old == pair.0 && pair.0 != pair.1 }
            }
        }
    }

    // --- [CONTRAST]

    public func contrasts(in regions: [CGRect], using context: CIContext? = nil) async throws(RenderingError) -> [Float] {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let clipped = regions.map { bounds.intersection($0).integral }
        switch clipped.first(where: \.hasFinitePixels) {
        case nil: return Array(repeating: 0, count: regions.count)
        case _?:
            switch RGBByteLayout(image: self).flatMap({ layout in withPixelBytes { pixels in contrasts(in: clipped, pixels: pixels, weights: layout.weights) } }) {
            case let contrasts?: return contrasts
            case nil: return try await contrastsWithCoreImage(in: clipped, context: context ?? ImageResources.bitmapContext())
            }
        }
    }

    private func contrasts(in regions: some Sequence<CGRect>, pixels: RawSpan, weights: SIMD4<Float>) -> [Float] {
        pixels.withUnsafeBytes { source in
            let bytes = unsafe source.bindMemory(to: UInt8.self).baseAddress.unsafelyUnwrapped
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: width * 4) { rgba in
                withUnsafeTemporaryAllocation(of: Float.self, capacity: width) { luma in
                    withUnsafeBytes(of: weights) { kernel in
                        let floats = unsafe rgba.baseAddress.unsafelyUnwrapped
                        let outputs = unsafe luma.baseAddress.unsafelyUnwrapped
                        let coefficients = unsafe kernel.bindMemory(to: Float.self).baseAddress.unsafelyUnwrapped
                        return regions.map { region in
                            switch region {
                            case let region where region.hasFinitePixels:
                                let columns = Int(region.width)
                                let firstByte = Int(region.minX) &* 4
                                let rows = (height - Int(region.maxY))..<(height - Int(region.minY))
                                let values = unsafe UnsafeBufferPointer(start: outputs, count: columns)
                                let extrema = rows.reduce((low: Float.infinity, high: -Float.infinity)) { extrema, row in
                                    let input = unsafe bytes + (row &* bytesPerRow &+ firstByte)
                                    unsafe vDSP_vfltu8(input, 1, floats, 1, vDSP_Length(columns &* 4))
                                    unsafe vDSP_desamp(floats, 4, coefficients, outputs, vDSP_Length(columns), 4)
                                    return unsafe (min(extrema.low, vDSP.minimum(values)), max(extrema.high, vDSP.maximum(values)))
                                }
                                return extrema.high - extrema.low
                            default: return 0
                            }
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
        let luminance = matrix.outputImage
        return try await regions.concurrentMap { region throws(RenderingError) in
            let range = CIFilter.areaMinMaxRed()
            range.inputImage = luminance
            range.extent = region
            switch (region.hasFinitePixels, range.outputImage) {
            case (true, let output?): return try await context.floatPixels(of: output, in: output.extent).first.map { pixel in pixel.y - pixel.x } ?? 0
            case (true, nil): throw .renderFailed(nil)
            case (false, _): return 0
            }
        }
    }
}
