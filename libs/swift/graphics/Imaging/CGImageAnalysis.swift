import Accelerate
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins

// --- [CONSTANTS] -----------------------------------------------------------------------

private let lumaScale: Float = 256_000
private let rec709Matrix = vImage_ARGBToYpCbCrMatrix.itu_R_709_2
private let lumaRedWeight = Int((rec709Matrix.R_Yp * lumaScale).rounded())
private let lumaGreenWeight = Int((rec709Matrix.G_Yp * lumaScale).rounded())
private let lumaBlueWeight = Int((rec709Matrix.B_Yp * lumaScale).rounded())
private let lumaDivisor = lumaScale * Float(UInt8.max)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    public func scaled(longestSide: Int, using context: CIContext? = nil) throws(ImagingError) -> CGImage {
        guard width > 0, height > 0 else {
            throw ImagingError(subject: "Scale \(width)x\(height)", reason: .invalidDimension(width: width, height: height))
        }
        guard longestSide > 0 else {
            throw ImagingError(subject: "Scale \(width)x\(height)", reason: .invalidDimension(width: longestSide, height: longestSide))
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
        let activeContext = context ?? ImagingContextCache.sharedContext
        guard let scaled = activeContext.createCGImage(placed, from: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight), format: outputFormat, colorSpace: colorSpace) else {
            throw ImagingError(subject: "Scale \(width)x\(height)", reason: .renderFailed(nil))
        }
        return scaled
    }

    public func drew(after first: CGImage, _ second: CGImage, using context: CIContext? = nil) throws(ImagingError) -> Bool {
        guard first.width == width, first.height == height, second.width == width, second.height == height else { return true }
        guard width > 0, height > 0 else { return false }
        return switch fastDrewSIMD8(after: first, second) {
            case let result?: result
            case nil: try drewWithCoreImage(after: first, second, context: context ?? ImagingContextCache.sharedContext)
        }
    }

    public func contrasts(in regions: [CGRect], using context: CIContext? = nil) throws(ImagingError) -> [Float] {
        guard !regions.isEmpty else { return [] }
        guard width > 0, height > 0 else { return Array(repeating: 0, count: regions.count) }
        guard
            bitsPerPixel == 32, bitsPerComponent == 8,
            let offsets = Self.rgbByteOffsets(for: bitmapInfo),
            let rawData = dataProvider?.data,
            let required = Self.requiredBitmapBytes(width: width, height: height, bytesPerRow: bytesPerRow),
            CFDataGetLength(rawData) >= required,
            let base = unsafe CFDataGetBytePtr(rawData)
        else {
            return try contrastsWithCoreImage(in: regions, context: context ?? ImagingContextCache.sharedContext)
        }
        let span = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: base, count: CFDataGetLength(rawData)))
        return Self.contrastsFast(
            span: span,
            stride: bytesPerRow,
            width: width,
            height: height,
            offsets: offsets,
            regions: regions,
        )
    }

    // --- [FAST_PATHS]

    private func fastDrewSIMD8(after first: CGImage, _ second: CGImage) -> Bool? {
        guard
            bitsPerPixel == 32, bitsPerComponent == 8,
            first.bitsPerPixel == 32, first.bitsPerComponent == 8, first.bitmapInfo == bitmapInfo, first.colorSpace == colorSpace,
            second.bitsPerPixel == 32, second.bitsPerComponent == 8, second.bitmapInfo == bitmapInfo, second.colorSpace == colorSpace,
            let mask = Self.pixelMask(for: bitmapInfo),
            let firstData = first.dataProvider?.data,
            let secondData = second.dataProvider?.data,
            let afterData = dataProvider?.data,
            let minFirst = Self.requiredBitmapBytes(width: width, height: height, bytesPerRow: first.bytesPerRow),
            let minSecond = Self.requiredBitmapBytes(width: width, height: height, bytesPerRow: second.bytesPerRow),
            let minAfter = Self.requiredBitmapBytes(width: width, height: height, bytesPerRow: bytesPerRow),
            CFDataGetLength(firstData) >= minFirst,
            CFDataGetLength(secondData) >= minSecond,
            CFDataGetLength(afterData) >= minAfter,
            let firstBase = unsafe CFDataGetBytePtr(firstData),
            let secondBase = unsafe CFDataGetBytePtr(secondData),
            let afterBase = unsafe CFDataGetBytePtr(afterData)
        else {
            return nil
        }
        let spanA = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: firstBase, count: CFDataGetLength(firstData)))
        let spanB = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: secondBase, count: CFDataGetLength(secondData)))
        let spanC = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: afterBase, count: CFDataGetLength(afterData)))
        return Self.drewFastSIMD8(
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

    private static func requiredBitmapBytes(width: Int, height: Int, bytesPerRow: Int) -> Int? {
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= rowBytes else { return nil }
        let (priorRowsBytes, priorOverflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (totalBytes, totalOverflow) = priorRowsBytes.addingReportingOverflow(rowBytes)
        guard !priorOverflow, !totalOverflow else { return nil }
        return totalBytes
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
        let vectorCount = width / 8
        let tailStart = vectorCount * 8
        let vecMask = SIMD8<UInt32>(repeating: mask)
        for row in 0..<height {
            let rowA = row &* strideA
            let rowB = row &* strideB
            let rowC = row &* strideC
            for chunk in 0..<vectorCount {
                let offset = chunk &* 32
                let vecB = unsafe spanB.unsafeLoadUnaligned(fromByteOffset: rowB &+ offset, as: SIMD8<UInt32>.self) & vecMask
                let vecC = unsafe spanC.unsafeLoadUnaligned(fromByteOffset: rowC &+ offset, as: SIMD8<UInt32>.self) & vecMask
                let changed = vecB .!= vecC
                guard any(changed) else { continue }
                let vecA = unsafe spanA.unsafeLoadUnaligned(fromByteOffset: rowA &+ offset, as: SIMD8<UInt32>.self) & vecMask
                if any(changed .& (vecA .== vecB)) { return true }
            }
            for col in tailStart..<width {
                let offset = col &* 4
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
                UInt32(littleEndian: ~(UInt32(0xFF) << ((6 - offsets.r - offsets.g - offsets.b) * 8)))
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

    private func drewWithCoreImage(after first: CGImage, _ second: CGImage, context: CIContext) throws(ImagingError) -> Bool {
        let refusal = ImagingError(subject: "Drawn \(width)x\(height)", reason: .renderFailed(nil))
        let after = CIImage(cgImage: self)
        let stills: [CIImage] = [CIImage(cgImage: first), CIImage(cgImage: second), after]
        let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)
        let code = CGFloat(UInt8.max)
        let lanes: [[CIImage]] = try [
            stills.map { still in still.settingAlphaOne(in: still.extent) },
            stills.map { still throws(ImagingError) -> CIImage in
                let coverage = CIFilter.colorMatrix()
                coverage.inputImage = still
                coverage.rVector = alpha
                coverage.gVector = alpha
                coverage.bVector = alpha
                coverage.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                coverage.biasVector = alpha
                guard let lane = coverage.outputImage else { throw refusal }
                return lane
            },
        ]
        let drawn: [CIImage] = try lanes.map { lane throws(ImagingError) -> CIImage in
            let changes: [CIImage] = try zip(lane, lane.dropFirst()).map { back, front throws(ImagingError) -> CIImage in
                let difference = CIFilter.differenceBlendMode()
                difference.inputImage = front
                difference.backgroundImage = back
                let scaled = CIFilter.colorMatrix()
                scaled.inputImage = difference.outputImage
                scaled.rVector = CIVector(x: code, y: 0, z: 0, w: 0)
                scaled.gVector = CIVector(x: 0, y: code, z: 0, w: 0)
                scaled.bVector = CIVector(x: 0, y: 0, z: code, w: 0)
                let clamped = CIFilter.colorClamp()
                clamped.inputImage = scaled.outputImage
                guard let change = clamped.outputImage else { throw refusal }
                return change
            }
            let stable = CIFilter.colorInvert()
            stable.inputImage = changes.first
            let drawing = CIFilter.multiplyBlendMode()
            drawing.inputImage = changes.last
            drawing.backgroundImage = stable.outputImage
            guard let mask = drawing.outputImage else { throw refusal }
            return mask
        }
        let joined = CIFilter.maximumCompositing()
        joined.inputImage = drawn.last
        joined.backgroundImage = drawn.first
        let peak = CIFilter.areaMaximum()
        peak.inputImage = joined.outputImage
        peak.extent = after.extent
        guard let output = peak.outputImage else { throw refusal }
        var pixel: SIMD4<UInt8> = .zero
        context.clearCaches()
        unsafe context.render(output, toBitmap: &pixel, rowBytes: MemoryLayout<SIMD4<UInt8>>.size, bounds: output.extent, format: .RGBA8, colorSpace: nil)
        return SIMD3(pixel.x, pixel.y, pixel.z) != .zero
    }

    private func contrastsWithCoreImage(in regions: [CGRect], context: CIContext) throws(ImagingError) -> [Float] {
        let refusal = ImagingError(subject: "Contrast \(width)x\(height)", reason: .renderFailed(nil))
        let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let weights = CIVector(x: CGFloat(rec709Matrix.R_Yp), y: CGFloat(rec709Matrix.G_Yp), z: CGFloat(rec709Matrix.B_Yp), w: 0)
        let luma = CIFilter.colorMatrix()
        luma.inputImage = CIImage(cgImage: self)
        luma.rVector = weights
        luma.gVector = weights
        luma.bVector = weights
        let plane: CIImage? = luma.outputImage
        return try regions.map { (region: CGRect) throws(ImagingError) -> Float in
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
