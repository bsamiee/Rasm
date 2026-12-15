internal import Accelerate
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Encoding
internal import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let rec709 = vImage_ARGBToYpCbCrMatrix.itu_R_709_2

// --- [MODELS] --------------------------------------------------------------------------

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

extension CGSize {
    package func fittedPixels(longestSide: Int) throws(RenderingError) -> (width: Int, height: Int) {
        try RenderingError.require(longestSide > 0 && width > 0 && height > 0 && width.isFinite && height.isFinite, .parameters)
        let scale = min(1, CGFloat(longestSide) / max(width, height))
        return switch (Int(exactly: (width * scale).rounded()), Int(exactly: (height * scale).rounded())) {
        case (let w?, let h?): (max(1, w), max(1, h))
        default: throw .init(.unmet(.region))
        }
    }
}

extension CIImage {
    package func fitted(longestSide: Int) throws(RenderingError) -> (image: CIImage, width: Int, height: Int) {
        let (bounds, _, _) = try extent.finitePixelExtent()
        let (width, height) = try bounds.size.fittedPixels(longestSide: longestSide)
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        let transform = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
        let scale = CGAffineTransform(scaleX: target.width / bounds.width, y: target.height / bounds.height)
        let image = transformed(by: transform.concatenating(scale), highQualityDownsample: target.size != bounds.size)
        return (image.cropped(to: target), width, height)
    }
}

extension CGImage {
    // --- [SCALING]

    public func scaled(longestSide: Int, using context: CIContext? = nil) throws(RenderingError) -> CGImage {
        let longest = max(width, height)
        switch (min(width, height), longestSide) {
        case (...0, _), (_, ...0): throw .init(.unmet(.parameters))
        case (_, let side) where side < longest:
            let (scaled, _, _) = try CIImage(cgImage: self).fitted(longestSide: longestSide)
            let floating = bitmapInfo.component == .float
            let model = colorSpace?.model ?? .unknown
            let format: CIFormat =
                switch (bitsPerComponent, model) {
                case (...8, .monochrome): .LA8
                case (9...16, .monochrome): floating ? .LAh : .LA16
                case (_, .monochrome): .LAf
                case (...8, _): .RGBA8
                case (9...16, _): floating ? .RGBAh : .RGBA16
                default: .RGBAf
                }
            let outputSpace: CGColorSpace? =
                switch model {
                case .rgb, .monochrome: colorSpace
                default: nil
                }
            return switch (context ?? ImagingContextCache.displayP3).createCGImage(scaled, from: scaled.extent, format: format, colorSpace: outputSpace) {
            case let output?: output
            case nil: throw .init(.renderFailed(nil))
            }
        default: return self
        }
    }

    // --- [DRAW_COMPARISON]

    public func drew(after first: CGImage, _ second: CGImage, using context: CIContext? = nil) throws(RenderingError) -> Bool {
        switch (first.width, first.height, second.width, second.height, self === second) {
        case (width, height, width, height, false) where width > 0 && height > 0:
            switch drewInProvider(after: first, second) {
            case let result?: return result
            case nil: return try drewWithCoreImage(after: first, second, context: context ?? ImagingContextCache.displayP3)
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
                                    let a = unsafe before.unsafeLoadUnaligned(fromUncheckedByteOffset: startA &+ offset, as: UInt32.self)
                                    let b = unsafe reference.unsafeLoadUnaligned(fromUncheckedByteOffset: startB &+ offset, as: UInt32.self)
                                    let c = unsafe current.unsafeLoadUnaligned(fromUncheckedByteOffset: startC &+ offset, as: UInt32.self)
                                    return (b ^ c) & layout.comparisonMask != 0 && (a ^ b) & layout.comparisonMask == 0
                                }
                            default:
                                return stride(from: 0, to: width, by: lanes).contains { column in
                                    let offset = min(column, width - lanes) &* MemoryLayout<UInt32>.stride
                                    let b = unsafe reference.unsafeLoadUnaligned(fromUncheckedByteOffset: startB &+ offset, as: SIMD8<UInt32>.self)
                                    let c = unsafe current.unsafeLoadUnaligned(fromUncheckedByteOffset: startC &+ offset, as: SIMD8<UInt32>.self)
                                    let changed = ((b ^ c) & vectorMask) .!= .zero
                                    return any(changed)
                                        && {
                                            let a = unsafe before.unsafeLoadUnaligned(fromUncheckedByteOffset: startA &+ offset, as: SIMD8<UInt32>.self)
                                            return any(changed .& (((a ^ b) & vectorMask) .== .zero))
                                        }()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func drewWithCoreImage(after first: CGImage, _ second: CGImage, context: CIContext) throws(RenderingError) -> Bool {
        let stripHeight = min(height, 32)
        let bytesPerColumn = stripHeight * 3 * MemoryLayout<SIMD4<Float>>.stride
        try RenderingError.require(width <= Int.max / bytesPerColumn, .capacity(width, limit: Int.max / bytesPerColumn))
        let a = CIImage(cgImage: first)
        let b = CIImage(cgImage: second)
        let c = CIImage(cgImage: self)
        let stripPixels = width * stripHeight
        return try RenderingError.bridging(as: RenderingError.Reason.renderFailed) {
            try withUnsafeTemporaryAllocation(of: SIMD4<Float>.self, capacity: stripPixels * 3) { pixels in
                let before = unsafe pixels.baseAddress.unsafelyUnwrapped
                let reference = unsafe before + stripPixels
                let current = unsafe reference + stripPixels
                return try stride(from: 0, to: height, by: stripHeight).contains { y in
                    let rows = min(stripHeight, height - y)
                    let bounds = CGRect(x: 0, y: y, width: width, height: rows)
                    let count = width * rows
                    try unsafe context.renderFloatRGBA(b, into: reference, bounds: bounds)
                    try unsafe context.renderFloatRGBA(c, into: current, bounds: bounds)
                    switch (0..<count).first(where: { index in unsafe any(reference[index] .!= current[index]) }) {
                    case nil: return false
                    case let firstChange?:
                        try unsafe context.renderFloatRGBA(a, into: before, bounds: bounds)
                        return (firstChange..<count).contains { index in unsafe all(before[index] .== reference[index]) && any(reference[index] .!= current[index]) }
                    }
                }
            }
        }
    }

    // --- [CONTRAST]

    public func contrasts(in regions: [CGRect], using context: CIContext? = nil) throws(RenderingError) -> [Float] {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let clipped = regions.lazy.map { bounds.intersection($0).integral }
        switch clipped.first(where: \.hasFinitePixels) {
        case nil: return Array(repeating: 0, count: regions.count)
        case _?:
            switch RGBByteLayout(image: self).flatMap({ layout in withPixelBytes { pixels in contrasts(in: clipped, pixels: pixels, weights: layout.weights) } }) {
            case let contrasts?: return contrasts
            case nil: return try contrastsWithCoreImage(in: clipped, context: context ?? ImagingContextCache.displayP3)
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
                                let extrema = rows.reduce((low: Float.infinity, high: -Float.infinity)) { extrema, row in
                                    let input = unsafe bytes + (row &* bytesPerRow &+ firstByte)
                                    unsafe vDSP_vfltu8(input, 1, floats, 1, vDSP_Length(columns &* 4))
                                    unsafe vDSP_desamp(floats, 4, coefficients, outputs, vDSP_Length(columns), 4)
                                    var low: Float = 0
                                    var high: Float = 0
                                    unsafe vDSP_minv(outputs, 1, &low, vDSP_Length(columns))
                                    unsafe vDSP_maxv(outputs, 1, &high, vDSP_Length(columns))
                                    return (min(extrema.low, low), max(extrema.high, high))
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

    private func contrastsWithCoreImage(in regions: some Sequence<CGRect>, context: CIContext) throws(RenderingError) -> [Float] {
        let weights = CIVector(x: CGFloat(rec709.R_Yp), y: CGFloat(rec709.G_Yp), z: CGFloat(rec709.B_Yp), w: 0)
        let matrix = CIFilter.colorMatrix()
        let options: [CIImageOption: Any] = colorSpace?.model == .rgb ? [.colorSpace: NSNull()] : [:]
        matrix.inputImage = CIImage(cgImage: self, options: options)
        matrix.rVector = weights
        let range = CIFilter.areaMinMaxRed()
        range.inputImage = matrix.outputImage
        return try regions.map { region throws(RenderingError) in
            switch region {
            case let region where region.hasFinitePixels:
                range.extent = region
                switch range.outputImage {
                case let output?:
                    var pixel = SIMD4<Float>.zero
                    try unsafe context.renderFloatRGBA(output, into: &pixel, bounds: output.extent)
                    return pixel.y - pixel.x
                case nil: throw .init(.renderFailed(nil))
                }
            default: return 0
            }
        }
    }

    // --- [BORROWING]

    private func withPixelBytes<Value>(_ body: (RawSpan) -> Value?) -> Value? {
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: MemoryLayout<UInt32>.stride)
        let (priorRowsBytes, priorOverflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (required, totalOverflow) = priorRowsBytes.addingReportingOverflow(rowBytes)
        let bytes = !rowOverflow && !priorOverflow && !totalOverflow && bytesPerRow >= rowBytes && utType == nil ? dataProvider?.data : nil
        return bytes.flatMap { data in
            let size = CFDataGetLength(data)
            let base = size >= required ? unsafe CFDataGetBytePtr(data) : nil
            return unsafe base.flatMap { address in withExtendedLifetime(data) { body(unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: address, count: size))) } }
        }
    }
}

extension CIContext {
    func renderFloatRGBA(
        _ image: CIImage, into pixels: UnsafeMutablePointer<SIMD4<Float>>, bounds: CGRect, colorSpace: CGColorSpace? = nil, alphaMode: CIRenderDestinationAlphaMode = .premultiplied
    ) throws(RenderingError) {
        let width = Int(bounds.width)
        let destination = unsafe CIRenderDestination(
            bitmapData: UnsafeMutableRawPointer(pixels), width: width, height: Int(bounds.height), bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, format: .RGBAf)
        destination.alphaMode = alphaMode
        destination.colorSpace = colorSpace
        destination.isFlipped = true
        _ = try RenderingError.bridging(as: RenderingError.Reason.renderFailed) { try startTask(toRender: image, from: bounds, to: destination, at: .zero).waitUntilCompleted() }
    }
}
