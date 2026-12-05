import Accelerate
import AppKit
import CoreGraphics
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// --- [CONSTANTS] -----------------------------------------------------------------------

let rendering = CIContext(options: [.workingColorSpace: NSNull()])

private let annotationFill = CGColor(srgbRed: 1, green: 0.231, blue: 0.188, alpha: 1)
private let annotationText = CGColor(gray: 1, alpha: 1)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    func png() throws(ApplicationFailure) -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw ApplicationFailure(subject: UTType.png.identifier, reason: .noEncoder(extensions: []))
        }
        CGImageDestinationAddImage(destination, self, [kCGImageDestinationOptimizeColorForSharing: true] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ApplicationFailure(subject: "png \(width)x\(height)", reason: .absent) }
        return encoded as Data
    }

    func scaled(longestSide: Capture.LongestSide) throws(ApplicationFailure) -> CGImage {
        guard width > 0, height > 0 else { throw ApplicationFailure(subject: "scale \(width)x\(height)", reason: .absent) }
        let longest = max(width, height)
        guard longest > longestSide.rawValue else { return self }
        let factor = CGFloat(longestSide.rawValue) / CGFloat(longest)
        let targetWidth = max(1, Int((CGFloat(width) * factor).rounded()))
        let targetHeight = max(1, Int((CGFloat(height) * factor).rounded()))
        let source = CIImage(cgImage: self)
        let placed = source.transformed(
            by: CGAffineTransform(scaleX: CGFloat(targetWidth) / source.extent.width, y: CGFloat(targetHeight) / source.extent.height),
            highQualityDownsample: true,
        )
        guard let scaled = rendering.createCGImage(placed, from: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight), format: .RGBA8, colorSpace: colorSpace) else {
            throw ApplicationFailure(subject: "scale \(width)x\(height)", reason: .absent)
        }
        return scaled
    }

    func draw(_ annotations: [Capture.Annotation], in area: CGRect) throws(ApplicationFailure) -> CGImage {
        guard width > 0, height > 0, area.width > 0, area.height > 0 else { return self }
        let meeting: [Capture.Annotation] = annotations.filter { annotation in annotation.frame.intersects(area) }
        guard !meeting.isEmpty else { return self }
        let subject = "annotations \(width)x\(height)"
        let rgbSpace: CGColorSpace? = (colorSpace?.model == .rgb ? colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space = rgbSpace,
            let context = unsafe CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            )
        else {
            throw ApplicationFailure(subject: subject, reason: .absent)
        }
        let scale: (x: CGFloat, y: CGFloat) = (CGFloat(width) / area.width, CGFloat(height) / area.height)
        let pixel: CGFloat = min(scale.x, scale.y)
        let font = CTFontCreateUIFontForLanguage(.smallSystem, 11 * max(1, pixel) / pixel, nil) ?? CTFontCreateWithName("SFMono-Semibold" as CFString, 11 * max(1, pixel) / pixel, nil)
        let frames: [CGRect] = meeting.map(\.frame)
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale.x, y: -scale.y)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setLineWidth(max(1, pixel) / pixel)
        context.setStrokeColor(annotationFill)
        context.addRects(frames)
        context.strokePath()
        var placed: [CGRect] = []
        for annotation in meeting {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: annotation.label, attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true])
            )
            let bounds: CGRect = CTLineGetBoundsWithOptions(line, .excludeTypographicLeading)
            let size = CGSize(width: bounds.width + bounds.maxY / 2, height: bounds.height)
            let beside: [CGRect] = [
                CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.minY - size.height), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.minX, y: annotation.frame.maxY), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.maxX, y: annotation.frame.minY), size: size),
                CGRect(origin: CGPoint(x: annotation.frame.minX - size.width, y: annotation.frame.minY), size: size),
            ]
            let corner = CGPoint(x: min(max(annotation.frame.minX, area.minX), area.maxX - size.width), y: min(max(annotation.frame.minY, area.minY), area.maxY - size.height))
            let label: CGRect =
                beside.first { spot in
                    area.contains(spot) && placed.allSatisfy { held in !spot.intersects(held) }
                        && frames.allSatisfy { other in other.contains(annotation.frame) || !spot.intersects(other) }
                } ?? CGRect(origin: corner, size: size)
            placed.append(label)
            context.setFillColor(annotationFill)
            context.fill(label)
            context.setFillColor(annotationText)
            context.textPosition = CGPoint(x: label.minX + bounds.maxY / 4, y: label.minY + bounds.maxY)
            CTLineDraw(line, context)
        }
        guard let marked = context.makeImage() else { throw ApplicationFailure(subject: subject, reason: .absent) }
        return marked
    }

    func drew(after first: CGImage, _ second: CGImage) throws(ApplicationFailure) -> Bool {
        guard first.width == width, first.height == height, second.width == width, second.height == height else { return true }
        guard width > 0, height > 0 else { return false }
        if bitsPerPixel == 32, bitsPerComponent == 8,
            first.bitsPerPixel == 32, first.bitsPerComponent == 8, first.bitmapInfo == bitmapInfo, first.colorSpace == colorSpace,
            second.bitsPerPixel == 32, second.bitsPerComponent == 8, second.bitmapInfo == bitmapInfo, second.colorSpace == colorSpace,
            let mask = Self.pixelMask(for: bitmapInfo),
            let firstData = first.dataProvider?.data,
            let secondData = second.dataProvider?.data,
            let afterData = dataProvider?.data
        {
            let rowBytes = width * 4
            let firstStride = first.bytesPerRow
            let secondStride = second.bytesPerRow
            let afterStride = bytesPerRow
            let minFirst = (height - 1) * firstStride + rowBytes
            let minSecond = (height - 1) * secondStride + rowBytes
            let minAfter = (height - 1) * afterStride + rowBytes
            if firstStride >= rowBytes, secondStride >= rowBytes, afterStride >= rowBytes,
                CFDataGetLength(firstData) >= minFirst,
                CFDataGetLength(secondData) >= minSecond,
                CFDataGetLength(afterData) >= minAfter,
                let firstBase = unsafe CFDataGetBytePtr(firstData),
                let secondBase = unsafe CFDataGetBytePtr(secondData),
                let afterBase = unsafe CFDataGetBytePtr(afterData)
            {
                let vectorCount = width / 8
                let tailStart = vectorCount * 8
                let vecMask = SIMD8<UInt32>(repeating: mask)
                for row in 0..<height {
                    let pA = unsafe UnsafeRawPointer(firstBase.advanced(by: row * firstStride))
                    let pB = unsafe UnsafeRawPointer(secondBase.advanced(by: row * secondStride))
                    let pC = unsafe UnsafeRawPointer(afterBase.advanced(by: row * afterStride))
                    for chunk in 0..<vectorCount {
                        let offset = chunk &* 32
                        let vecB = unsafe pB.loadUnaligned(fromByteOffset: offset, as: SIMD8<UInt32>.self) & vecMask
                        let vecC = unsafe pC.loadUnaligned(fromByteOffset: offset, as: SIMD8<UInt32>.self) & vecMask
                        let changed = vecB .!= vecC
                        if any(changed) {
                            let vecA = unsafe pA.loadUnaligned(fromByteOffset: offset, as: SIMD8<UInt32>.self) & vecMask
                            if any(changed .& (vecA .== vecB)) { return true }
                        }
                    }
                    for col in tailStart..<width {
                        let offset = col &* 4
                        let pxB = unsafe pB.loadUnaligned(fromByteOffset: offset, as: UInt32.self) & mask
                        let pxC = unsafe pC.loadUnaligned(fromByteOffset: offset, as: UInt32.self) & mask
                        if pxB != pxC {
                            let pxA = unsafe pA.loadUnaligned(fromByteOffset: offset, as: UInt32.self) & mask
                            if pxA == pxB { return true }
                        }
                    }
                }
                return false
            }
        }
        return try drewWithCoreImage(after: first, second)
    }

    func contrasts(in regions: [CGRect]) throws(ApplicationFailure) -> [Float] {
        guard !regions.isEmpty else { return [] }
        guard width > 0, height > 0 else { return Array(repeating: 0, count: regions.count) }
        if bitsPerPixel == 32, bitsPerComponent == 8,
            let offsets = Self.rgbByteOffsets(for: bitmapInfo),
            let rawData = dataProvider?.data,
            bytesPerRow >= width * 4,
            CFDataGetLength(rawData) >= (height - 1) * bytesPerRow + width * 4,
            let base = unsafe CFDataGetBytePtr(rawData)
        {
            let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
            let stride = bytesPerRow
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
                    let rowPtr = unsafe base.advanced(by: row &* stride)
                    var byteOffset = colStart &* 4
                    let endOffset = colEnd &* 4
                    while byteOffset < endOffset {
                        let r = unsafe Int(rowPtr[byteOffset &+ rOff])
                        let g = unsafe Int(rowPtr[byteOffset &+ gOff])
                        let b = unsafe Int(rowPtr[byteOffset &+ bOff])
                        let luma = 54_426 &* r &+ 183_091 &* g &+ 18_483 &* b
                        if luma < minLuma { minLuma = luma }
                        if luma > maxLuma { maxLuma = luma }
                        byteOffset &+= 4
                    }
                }
                return Float(maxLuma - minLuma) / (256_000.0 * 255.0)
            }
        }
        return try contrastsWithCoreImage(in: regions)
    }

    // --- [FALLBACKS]

    private static func pixelMask(for info: CGBitmapInfo) -> UInt32? {
        guard let offsets = rgbByteOffsets(for: info) else { return nil }
        switch info.alpha {
            case .noneSkipFirst, .noneSkipLast:
                let unusedByte = 6 - offsets.r - offsets.g - offsets.b
                return UInt32(littleEndian: ~(UInt32(0xFF) << (unusedByte * 8)))
            case .premultipliedFirst, .first, .premultipliedLast, .last:
                return UInt32.max
            default:
                return nil
        }
    }

    private static func rgbByteOffsets(for info: CGBitmapInfo) -> (r: Int, g: Int, b: Int)? {
        guard info.component == .integer else { return nil }
        switch (info.byteOrder, info.alpha) {
            case (.order32Little, .premultipliedFirst), (.order32Little, .first), (.order32Little, .noneSkipFirst):
                return (r: 2, g: 1, b: 0)
            case (.order32Little, .premultipliedLast), (.order32Little, .last), (.order32Little, .noneSkipLast):
                return (r: 3, g: 2, b: 1)
            case (.order32Big, .premultipliedLast), (.order32Big, .last), (.order32Big, .noneSkipLast),
                (.orderDefault, .premultipliedLast), (.orderDefault, .last), (.orderDefault, .noneSkipLast):
                return (r: 0, g: 1, b: 2)
            case (.order32Big, .premultipliedFirst), (.order32Big, .first), (.order32Big, .noneSkipFirst),
                (.orderDefault, .premultipliedFirst), (.orderDefault, .first), (.orderDefault, .noneSkipFirst):
                return (r: 1, g: 2, b: 3)
            default:
                return nil
        }
    }

    private func drewWithCoreImage(after first: CGImage, _ second: CGImage) throws(ApplicationFailure) -> Bool {
        let refusal = ApplicationFailure(subject: "drawn \(width)x\(height)", reason: .refused)
        let after = CIImage(cgImage: self)
        let stills: [CIImage] = [CIImage(cgImage: first), CIImage(cgImage: second), after]
        let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)
        let code = CGFloat(UInt8.max)
        let lanes: [[CIImage]] = try [
            stills.map { still in still.settingAlphaOne(in: still.extent) },
            stills.map { still throws(ApplicationFailure) -> CIImage in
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
        let drawn: [CIImage] = try lanes.map { lane throws(ApplicationFailure) -> CIImage in
            let changes: [CIImage] = try zip(lane, lane.dropFirst()).map { back, front throws(ApplicationFailure) -> CIImage in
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
        unsafe rendering.render(output, toBitmap: &pixel, rowBytes: MemoryLayout<SIMD4<UInt8>>.size, bounds: output.extent, format: .RGBA8, colorSpace: nil)
        return SIMD3(pixel.x, pixel.y, pixel.z) != .zero
    }

    private func contrastsWithCoreImage(in regions: [CGRect]) throws(ApplicationFailure) -> [Float] {
        let refusal = ApplicationFailure(subject: "contrast \(width)x\(height)", reason: .refused)
        let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let matrix = vImage_ARGBToYpCbCrMatrix.itu_R_709_2
        let weights = CIVector(x: CGFloat(matrix.R_Yp), y: CGFloat(matrix.G_Yp), z: CGFloat(matrix.B_Yp), w: 0)
        let luma = CIFilter.colorMatrix()
        luma.inputImage = CIImage(cgImage: self)
        luma.rVector = weights
        luma.gVector = weights
        luma.bVector = weights
        let plane: CIImage? = luma.outputImage
        return try regions.map { (region: CGRect) throws(ApplicationFailure) -> Float in
            let clamped = region.integral.intersection(imageBounds)
            guard !clamped.isNull, !clamped.isEmpty else { return 0 }
            let range = CIFilter.areaMinMaxRed()
            range.inputImage = plane
            range.extent = clamped
            guard let output = range.outputImage else { throw refusal }
            var pixel: SIMD4<Float> = .zero
            unsafe rendering.render(output, toBitmap: &pixel, rowBytes: MemoryLayout<SIMD4<Float>>.size, bounds: output.extent, format: .RGBAf, colorSpace: nil)
            return pixel.y - pixel.x
        }
    }
}

extension Data {
    func scale(longestSide: Capture.LongestSide) throws(ApplicationFailure) -> CGImage {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: longestSide.rawValue] as CFDictionary
        guard let image = CGImageSourceCreateWithData(self as CFData, nil).flatMap({ source in CGImageSourceCreateThumbnailAtIndex(source, 0, options) }) else {
            throw ApplicationFailure(subject: "image", reason: .absent)
        }
        return image
    }
}
