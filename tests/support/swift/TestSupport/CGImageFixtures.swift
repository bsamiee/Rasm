package import CoreFoundation
package import CoreGraphics
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct RGBA8Raster: Equatable, Sendable {
    package let width: Int
    package let height: Int
    package let pixels: [SIMD4<UInt8>]

    package subscript(x: Int, y: Int) -> SIMD4<UInt8> {
        precondition((0..<width).contains(x) && (0..<height).contains(y))
        return pixels[y * width + x]
    }

    package func snapped(to reference: Self, within tolerance: UInt8) -> Self {
        Self(width: width, height: height, pixels: zip(pixels, reference.pixels).map { pixel, target in pixel.snapped(to: target, within: tolerance) })
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

package enum CGImageFixtureError: Error, Equatable {
    case invalidDimensions(width: Int, height: Int)
    case invalidBandCount(count: Int, height: Int)
    case invalidColorSpace(name: String)
    case nonRGBColorSpace(name: String)
    case bitmapCreationFailed(width: Int, height: Int, bitsPerComponent: Int, bitmapInfo: CGBitmapInfo, colorSpace: String)
    case imageCreationFailed
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    package static func bitmap(
        width: Int, height: Int, colorSpace: CFString = CGColorSpace.sRGB, bitmapInfo: CGBitmapInfo = .init(alpha: .premultipliedFirst, byteOrder: .order32Little),
        bitsPerComponent: Int = UInt8.bitWidth, fill: CGColor = .clear, drawing: (CGContext) -> Void = { _ in }
    ) throws(CGImageFixtureError) -> CGImage {
        switch (width, height) {
        case (1..., 1...):
            let space = try namedColorSpace(colorSpace)
            let bitmap =
                bitsPerComponent > 0 ? unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo) : nil
            switch bitmap {
            case let context?:
                context.setBlendMode(.copy)
                context.setFillColor(fill)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setBlendMode(.normal)
                drawing(context)
                return switch context.makeImage() {
                case let image?: image
                case nil: throw .imageCreationFailed
                }
            case nil: throw .bitmapCreationFailed(width: width, height: height, bitsPerComponent: bitsPerComponent, bitmapInfo: bitmapInfo, colorSpace: colorSpace as String)
            }
        default: throw .invalidDimensions(width: width, height: height)
        }
    }

    package static func grayscaleBands(_ count: Int, width: Int, height: Int, colorSpace: CFString = CGColorSpace.sRGB) throws(CGImageFixtureError) -> CGImage {
        switch count {
        case 2... where count <= height:
            return try bitmap(width: width, height: height, colorSpace: colorSpace) { context in
                (0..<count).forEach { band in
                    let lower = count.dividingFullWidth(height.multipliedFullWidth(by: band)).quotient
                    let upper = count.dividingFullWidth(height.multipliedFullWidth(by: band + 1)).quotient
                    let gray = CGFloat(band) / CGFloat(count - 1)
                    context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
                    context.fill(CGRect(x: 0, y: lower, width: width, height: upper - lower))
                }
            }
        default: throw .invalidBandCount(count: count, height: height)
        }
    }

    package func premultipliedRGBA8(in colorSpace: CFString) throws(CGImageFixtureError) -> RGBA8Raster {
        let width = self.width
        let height = self.height
        let bytesPerPixel = MemoryLayout<SIMD4<UInt8>>.stride
        let pixelCount =
            switch (width, height) {
            case (1..., 1...) where width <= Int.max / bytesPerPixel / height: width * height
            default: throw .invalidDimensions(width: width, height: height)
            }
        let space = try Self.namedColorSpace(colorSpace, requiringRGB: true)
        let layout = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: pixelCount)
        try pixels.withUnsafeMutableBufferPointer { buffer throws(CGImageFixtureError) in
            switch unsafe CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: UInt8.bitWidth, bytesPerRow: width * bytesPerPixel, space: space, bitmapInfo: layout) {
            case let context?:
                context.contentToneMappingInfo = .none
                context.setBlendMode(.copy)
                context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            case nil: throw .bitmapCreationFailed(width: width, height: height, bitsPerComponent: UInt8.bitWidth, bitmapInfo: layout, colorSpace: colorSpace as String)
            }
        }
        return RGBA8Raster(width: width, height: height, pixels: pixels)
    }

    private static func namedColorSpace(_ name: CFString, requiringRGB: Bool = false) throws(CGImageFixtureError) -> CGColorSpace {
        switch CGColorSpace(name: name) {
        case let space? where !requiringRGB || space.model == .rgb: space
        case .some: throw .nonRGBColorSpace(name: name as String)
        case nil: throw .invalidColorSpace(name: name as String)
        }
    }
}
