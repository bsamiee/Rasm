package import Accelerate
package import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

package enum OffscreenCanvas: Sendable {
    package enum Preset: String, CaseIterable, Sendable {
        case tile256
        case hd1080
        case uhd4k
        case retina5k
        case unaligned257x63

        package var width: Int {
            switch self {
            case .tile256: 256
            case .hd1080: 1920
            case .uhd4k: 3840
            case .retina5k: 5120
            case .unaligned257x63: 257
            }
        }

        package var height: Int {
            switch self {
            case .tile256: 256
            case .hd1080: 1080
            case .uhd4k: 2160
            case .retina5k: 2880
            case .unaligned257x63: 63
            }
        }

        package var size: CGSize { CGSize(width: width, height: height) }
    }

    package enum Gamut: String, CaseIterable, Sendable {
        case displayP3
        case sRGB

        package var colorSpaceName: CFString {
            switch self {
            case .displayP3: CGColorSpace.displayP3
            case .sRGB: CGColorSpace.sRGB
            }
        }
    }

    package enum PixelLayout: String, CaseIterable, Sendable {
        case bgra32Little
        case rgba32Big
        case rgba32Little
        case argb32Big

        package var bitmapInfo: CGBitmapInfo {
            switch self {
            case .bgra32Little: CGBitmapInfo(alpha: .premultipliedFirst, byteOrder: .order32Little)
            case .rgba32Big: CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
            case .rgba32Little: CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Little)
            case .argb32Big: CGBitmapInfo(alpha: .premultipliedFirst, byteOrder: .order32Big)
            }
        }
    }

    package struct Spec: Hashable, Sendable {
        package let width: Int
        package let height: Int
        package let gamut: Gamut
        package let layout: PixelLayout

        package init(width: Int, height: Int, gamut: Gamut = .displayP3, layout: PixelLayout = .bgra32Little) {
            self.width = width
            self.height = height
            self.gamut = gamut
            self.layout = layout
        }

        package init(preset: Preset, gamut: Gamut = .displayP3, layout: PixelLayout = .bgra32Little) { self.init(width: preset.width, height: preset.height, gamut: gamut, layout: layout) }
    }

    // --- [CONSTANTS]

    package static let allCombinations: [Spec] = Preset.allCases.flatMap { preset in
        Gamut.allCases.flatMap { gamut in PixelLayout.allCases.map { layout in Spec(preset: preset, gamut: gamut, layout: layout) } }
    }

    // --- [FACTORIES]

    package static func makeColorSpace(_ gamut: Gamut) throws(OffscreenCanvasError) -> CGColorSpace {
        switch CGColorSpace(name: gamut.colorSpaceName) {
        case let colorSpace?: colorSpace
        case nil: throw .colorSpaceUnavailable(gamut)
        }
    }

    package static func makeContext(_ spec: Spec) throws(OffscreenCanvasError) -> CGContext {
        let colorSpace: CGColorSpace = try makeColorSpace(spec.gamut)
        switch unsafe CGContext(data: nil, width: spec.width, height: spec.height, bitsPerComponent: 8, bytesPerRow: spec.width * 4, space: colorSpace, bitmapInfo: spec.layout.bitmapInfo) {
        case let context?: return context
        case nil: throw .contextCreationFailed(spec)
        }
    }

    package static func makeImage(_ spec: Spec, draw: (CGContext) -> Void) throws(OffscreenCanvasError) -> CGImage {
        let context: CGContext = try makeContext(spec)
        draw(context)
        switch context.makeImage() {
        case let image?: return image
        case nil: throw .imageCreationFailed(spec)
        }
    }

    package static func makeSolidImage(_ spec: Spec, red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) throws(OffscreenCanvasError) -> CGImage {
        let colorSpace = try makeColorSpace(spec.gamut)
        let color =
            switch unsafe CGColor(colorSpace: colorSpace, components: [red, green, blue, alpha]) {
            case let color?: color
            case nil: throw OffscreenCanvasError.colorSpaceUnavailable(spec.gamut)
            }
        return try makeImage(spec) { context in
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: spec.width, height: spec.height))
        }
    }

    package static func makeBandsImage(_ spec: Spec, bands: Int = 16) throws(OffscreenCanvasError) -> CGImage {
        let count: Int = max(2, bands)
        return try makeImage(spec) { context in
            let width: Int = context.width
            let height: Int = context.height
            (0..<count).forEach { band in
                let level = CGFloat(band) / CGFloat(count - 1)
                let top: Int = band * height / count
                let nextTop: Int = (band + 1) * height / count
                context.setFillColor(red: level, green: level, blue: level, alpha: 1)
                context.fill(CGRect(x: 0, y: top, width: width, height: max(1, nextTop - top)))
            }
        }
    }

    package static func makePixelBuffer(_ spec: Spec) -> vImage.PixelBuffer<vImage.Interleaved8x4> {
        let width: Int = spec.width
        let height: Int = spec.height
        let buffer = vImage.PixelBuffer<vImage.Interleaved8x4>(width: width, height: height)
        unsafe buffer.withUnsafeMutableBufferPointer { pixels in
            (0..<height).forEach { y in
                (0..<width).forEach { x in
                    let base: Int = (y * width + x) * 4
                    let red = UInt8((x * 255) / max(1, width - 1))
                    let green = UInt8((y * 255) / max(1, height - 1))
                    let blue = UInt8(((x + y) * 255) / max(1, width + height - 2))
                    let (c0, c1, c2, c3): (UInt8, UInt8, UInt8, UInt8) =
                        switch spec.layout {
                        case .bgra32Little: (blue, green, red, 255)
                        case .rgba32Big: (red, green, blue, 255)
                        case .rgba32Little: (255, blue, green, red)
                        case .argb32Big: (255, red, green, blue)
                        }
                    unsafe pixels[base] = c0
                    unsafe pixels[base + 1] = c1
                    unsafe pixels[base + 2] = c2
                    unsafe pixels[base + 3] = c3
                }
            }
        }
        return buffer
    }

    package static func rgba8Pixels(from image: CGImage, gamut: Gamut = .displayP3) throws(OffscreenCanvasError) -> [UInt8] {
        let width: Int = image.width
        let height: Int = image.height
        let spec = Spec(width: width, height: height, gamut: gamut, layout: .rgba32Big)
        let colorSpace: CGColorSpace = try makeColorSpace(gamut)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Void? = bytes.withUnsafeMutableBytes { rawBuffer in
            let context = unsafe CGContext(
                data: rawBuffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace, bitmapInfo: spec.layout.bitmapInfo)
            return context.map { context in context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)) }
        }
        switch drawn {
        case .some: return bytes
        case nil: throw .contextCreationFailed(spec)
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

package enum OffscreenCanvasError: Error, Equatable, Sendable {
    case colorSpaceUnavailable(OffscreenCanvas.Gamut)
    case contextCreationFailed(OffscreenCanvas.Spec)
    case imageCreationFailed(OffscreenCanvas.Spec)
}
