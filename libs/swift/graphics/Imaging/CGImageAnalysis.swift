internal import Accelerate
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Errors

// --- [CONSTANTS] -----------------------------------------------------------------------

private let lumaScale: Float = 256_000
private let rec709Matrix = vImage_ARGBToYpCbCrMatrix.itu_R_709_2
private let lumaRedWeight = Int((rec709Matrix.R_Yp * lumaScale).rounded())
private let lumaGreenWeight = Int((rec709Matrix.G_Yp * lumaScale).rounded())
private let lumaBlueWeight = Int((rec709Matrix.B_Yp * lumaScale).rounded())
private let lumaDivisor = lumaScale * Float(UInt8.max)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    public func scaled(longestSide: Int, using context: CIContext? = nil) throws(DomainError<ImagingReason>) -> CGImage {
        guard width > 0, height > 0 else {
            throw DomainError<ImagingReason>(subject: "Scale \(width)x\(height)", reason: .invalidInput("invalid image dimensions \(width)x\(height)"))
        }
        guard longestSide > 0 else {
            throw DomainError<ImagingReason>(subject: "Scale \(width)x\(height)", reason: .invalidInput("longest side \(longestSide) must be positive"))
        }
        let longest = max(width, height)
        guard longest > longestSide else { return self }
        let factor = CGFloat(longestSide) / CGFloat(longest)
        let targetWidth = max(1, Int((CGFloat(width) * factor).rounded()))
        let targetHeight = max(1, Int((CGFloat(height) * factor).rounded()))
        let source = CIImage(cgImage: self)
        let placed = source.transformed(
            by: CGAffineTransform(scaleX: CGFloat(targetWidth) / source.extent.width, y: CGFloat(targetHeight) / source.extent.height),
            highQualityDownsample: true,
        )
        let outputFormat: CIFormat = bitsPerComponent > 8 ? .RGBAh : .RGBA8
        let activeContext = context ?? ImagingContextCache.displayP3
        guard let scaled = activeContext.createCGImage(placed, from: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight), format: outputFormat, colorSpace: colorSpace) else {
            throw DomainError<ImagingReason>(subject: "Scale \(width)x\(height)", reason: .renderFailed(nil))
        }
        return scaled
    }

    public func drew(after first: CGImage, _ second: CGImage, using context: CIContext? = nil) throws(DomainError<ImagingReason>) -> Bool {
        guard first.width == width, first.height == height, second.width == width, second.height == height else { return true }
        guard self !== second, width > 0, height > 0 else { return false }
        return switch fastDrewSIMD8(after: first, second) {
            case let result?: result
            case nil: try drewWithCoreImage(after: first, second, context: context ?? ImagingContextCache.displayP3)
        }
    }

    public func contrasts(in regions: [CGRect], using context: CIContext? = nil) throws(DomainError<ImagingReason>) -> [Float] {
        guard !regions.isEmpty else { return [] }
        guard width > 0, height > 0 else { return Array(repeating: 0, count: regions.count) }
        let fast = Self.rgbByteOffsets(for: bitmapInfo).flatMap { offsets in
            withRGBA8Span { span in
                Self.contrastsFast(
                    span: span,
                    stride: bytesPerRow,
                    width: width,
                    height: height,
                    offsets: offsets,
                    regions: regions,
                )
            }
        }
        return switch fast {
            case let result?: result
            case nil: try contrastsWithCoreImage(in: regions, context: context ?? ImagingContextCache.displayP3)
        }
    }

    // --- [FAST_PATHS]

    private func fastDrewSIMD8(after first: CGImage, _ second: CGImage) -> Bool? {
        guard
            first.bitmapInfo == bitmapInfo, first.colorSpace == colorSpace,
            second.bitmapInfo == bitmapInfo, second.colorSpace == colorSpace,
            let mask = Self.pixelMask(for: bitmapInfo)
        else {
            return nil
        }
        return first.withRGBA8Span { spanA in
            second.withRGBA8Span { spanB in
                withRGBA8Span { spanC in
                    Self.drewFastSIMD8(
                        spanA: spanA,
                        strideA: first.bytesPerRow,
                        spanB: spanB,
                        strideB: second.bytesPerRow,
                        spanC: spanC,
                        strideC: bytesPerRow,
                        width: width,
                        height: height,
                        mask: mask,
                    )
                }
            }
        }
    }

    private func withRGBA8Span<Value>(_ body: (RawSpan) -> Value?) -> Value? {
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: MemoryLayout<UInt32>.size)
        let (priorRowsBytes, priorOverflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (required, totalOverflow) = priorRowsBytes.addingReportingOverflow(rowBytes)
        guard
            bitsPerPixel == UInt32.bitWidth, bitsPerComponent == UInt8.bitWidth,
            !rowOverflow, !priorOverflow, !totalOverflow, bytesPerRow >= rowBytes,
            let data = dataProvider?.data,
            CFDataGetLength(data) >= required,
            let base = unsafe CFDataGetBytePtr(data)
        else {
            return nil
        }
        return withExtendedLifetime(data) {
            let span = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: base, count: CFDataGetLength(data)))
            return body(span)
        }
    }

    private static func drewFastSIMD8(
        spanA: RawSpan,
        strideA: Int,
        spanB: RawSpan,
        strideB: Int,
        spanC: RawSpan,
        strideC: Int,
        width: Int,
        height: Int,
        mask: UInt32,
    ) -> Bool {
        let vectorCount = width / SIMD8<UInt32>.scalarCount
        let tailStart = vectorCount * SIMD8<UInt32>.scalarCount
        let vecMask = SIMD8<UInt32>(repeating: mask)
        for row in 0..<height {
            let rowA = row &* strideA
            let rowB = row &* strideB
            let rowC = row &* strideC
            for chunk in 0..<vectorCount {
                let offset = chunk &* MemoryLayout<SIMD8<UInt32>>.size
                let vecB = unsafe spanB.unsafeLoadUnaligned(fromByteOffset: rowB &+ offset, as: SIMD8<UInt32>.self) & vecMask
                let vecC = unsafe spanC.unsafeLoadUnaligned(fromByteOffset: rowC &+ offset, as: SIMD8<UInt32>.self) & vecMask
                let changed = vecB .!= vecC
                guard any(changed) else { continue }
                let vecA = unsafe spanA.unsafeLoadUnaligned(fromByteOffset: rowA &+ offset, as: SIMD8<UInt32>.self) & vecMask
                if any(changed .& (vecA .== vecB)) { return true }
            }
            for col in tailStart..<width {
                let offset = col &* MemoryLayout<UInt32>.size
                let pxB = unsafe spanB.unsafeLoadUnaligned(fromByteOffset: rowB &+ offset, as: UInt32.self) & mask
                let pxC = unsafe spanC.unsafeLoadUnaligned(fromByteOffset: rowC &+ offset, as: UInt32.self) & mask
                guard pxB != pxC else { continue }
                let pxA = unsafe spanA.unsafeLoadUnaligned(fromByteOffset: rowA &+ offset, as: UInt32.self) & mask
                if pxA == pxB { return true }
            }
        }
        return false
    }

    private static func contrastsFast(
        span: RawSpan,
        stride: Int,
        width: Int,
        height: Int,
        offsets: (r: Int, g: Int, b: Int),
        regions: [CGRect],
    ) -> [Float] {
        let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let (rOff, gOff, bOff) = offsets
        return regions.map { region in
            let clamped = region.integral.intersection(imageBounds)
            guard !clamped.isNull, !clamped.isEmpty else { return 0 }
            let colStart = max(0, Int(clamped.minX))
            let colEnd = min(width, Int(clamped.maxX))
            let rowStart = max(0, height - Int(clamped.maxY))
            let rowEnd = min(height, height - Int(clamped.minY))
            guard colStart < colEnd, rowStart < rowEnd else { return 0 }
            var minLuma = Int.max
            var maxLuma = Int.min
            for row in rowStart..<rowEnd {
                let rowBase = row &* stride
                var byteOffset = rowBase &+ (colStart &* 4)
                let endOffset = rowBase &+ (colEnd &* 4)
                while byteOffset < endOffset {
                    let r = Int(span.load(fromByteOffset: byteOffset &+ rOff, as: UInt8.self))
                    let g = Int(span.load(fromByteOffset: byteOffset &+ gOff, as: UInt8.self))
                    let b = Int(span.load(fromByteOffset: byteOffset &+ bOff, as: UInt8.self))
                    let luma = lumaRedWeight &* r &+ lumaGreenWeight &* g &+ lumaBlueWeight &* b
                    minLuma = min(minLuma, luma)
                    maxLuma = max(maxLuma, luma)
                    byteOffset &+= 4
                }
            }
            return Float(maxLuma - minLuma) / lumaDivisor
        }
    }

    // --- [FALLBACKS]

    private static func pixelMask(for info: CGBitmapInfo) -> UInt32? {
        guard let offsets = rgbByteOffsets(for: info) else { return nil }
        return switch info.alpha {
            case .noneSkipFirst, .noneSkipLast:
                UInt32(
                    littleEndian: [offsets.r, offsets.g, offsets.b].reduce(0) { mask, byte in
                        mask | (UInt32(UInt8.max) << (byte * UInt8.bitWidth))
                    }
                )
            case .premultipliedFirst, .first, .premultipliedLast, .last:
                UInt32.max
            default:
                nil
        }
    }

    private static func rgbByteOffsets(for info: CGBitmapInfo) -> (r: Int, g: Int, b: Int)? {
        guard info.component == .integer else { return nil }
        return switch (info.byteOrder, info.alpha) {
            case (.order32Little, .premultipliedFirst), (.order32Little, .first), (.order32Little, .noneSkipFirst):
                (r: 2, g: 1, b: 0)
            case (.order32Little, .premultipliedLast), (.order32Little, .last), (.order32Little, .noneSkipLast):
                (r: 3, g: 2, b: 1)
            case (.order32Big, .premultipliedLast), (.order32Big, .last), (.order32Big, .noneSkipLast),
                (.orderDefault, .premultipliedLast), (.orderDefault, .last), (.orderDefault, .noneSkipLast):
                (r: 0, g: 1, b: 2)
            case (.order32Big, .premultipliedFirst), (.order32Big, .first), (.order32Big, .noneSkipFirst),
                (.orderDefault, .premultipliedFirst), (.orderDefault, .first), (.orderDefault, .noneSkipFirst):
                (r: 1, g: 2, b: 3)
            default:
                nil
        }
    }

    private func drewWithCoreImage(after first: CGImage, _ second: CGImage, context: CIContext) throws(DomainError<ImagingReason>) -> Bool {
        let stripHeight = min(height, 32)
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: MemoryLayout<SIMD4<Float>>.stride)
        let (stripPixels, pixelOverflow) = width.multipliedReportingOverflow(by: stripHeight)
        guard !rowOverflow, !pixelOverflow else {
            throw DomainError<ImagingReason>(subject: "Drawn \(width)x\(height)", reason: .invalidInput("image dimensions overflow fallback buffer"))
        }
        let firstImage = CIImage(cgImage: first)
        let secondImage = CIImage(cgImage: second)
        let afterImage = CIImage(cgImage: self)
        var firstBuffer: [SIMD4<Float>] = []
        var secondBuffer = [SIMD4<Float>](repeating: .zero, count: stripPixels)
        var afterBuffer = [SIMD4<Float>](repeating: .zero, count: stripPixels)
        for stripStart in stride(from: 0, to: height, by: stripHeight) {
            let rows = min(stripHeight, height - stripStart)
            let stripBounds = CGRect(x: 0, y: stripStart, width: width, height: rows)
            let count = width * rows
            Self.renderRGBAf(secondImage, into: &secondBuffer, rowBytes: rowBytes, bounds: stripBounds, context: context)
            Self.renderRGBAf(afterImage, into: &afterBuffer, rowBytes: rowBytes, bounds: stripBounds, context: context)
            guard (0..<count).contains(where: { index in any(secondBuffer[index] .!= afterBuffer[index]) }) else { continue }
            if firstBuffer.isEmpty {
                firstBuffer = [SIMD4<Float>](repeating: .zero, count: stripPixels)
            }
            Self.renderRGBAf(firstImage, into: &firstBuffer, rowBytes: rowBytes, bounds: stripBounds, context: context)
            if (0..<count).contains(where: { index in any(secondBuffer[index] .!= afterBuffer[index]) && all(firstBuffer[index] .== secondBuffer[index]) }) {
                return true
            }
        }
        return false
    }

    private static func renderRGBAf(
        _ image: CIImage,
        into buffer: inout [SIMD4<Float>],
        rowBytes: Int,
        bounds: CGRect,
        context: CIContext,
    ) {
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            unsafe context.render(image, toBitmap: base, rowBytes: rowBytes, bounds: bounds, format: .RGBAf, colorSpace: nil)
        }
    }

    private func contrastsWithCoreImage(in regions: [CGRect], context: CIContext) throws(DomainError<ImagingReason>) -> [Float] {
        let refusal = DomainError<ImagingReason>(subject: "Contrast \(width)x\(height)", reason: .renderFailed(nil))
        let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let weights = CIVector(x: CGFloat(rec709Matrix.R_Yp), y: CGFloat(rec709Matrix.G_Yp), z: CGFloat(rec709Matrix.B_Yp), w: 0)
        let luma = CIFilter.colorMatrix()
        luma.inputImage = CIImage(cgImage: self)
        luma.rVector = weights
        luma.gVector = weights
        luma.bVector = weights
        let plane: CIImage? = luma.outputImage
        return try regions.map { (region: CGRect) throws(DomainError<ImagingReason>) -> Float in
            let clamped = region.integral.intersection(imageBounds)
            guard !clamped.isNull, !clamped.isEmpty else { return 0 }
            let range = CIFilter.areaMinMaxRed()
            range.inputImage = plane
            range.extent = clamped
            guard let output = range.outputImage else { throw refusal }
            var pixel: SIMD4<Float> = .zero
            unsafe context.render(output, toBitmap: &pixel, rowBytes: MemoryLayout<SIMD4<Float>>.size, bounds: output.extent, format: .RGBAf, colorSpace: nil)
            return pixel.y - pixel.x
        }
    }
}
