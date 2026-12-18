package import CoreFoundation
package import CoreGraphics
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct RGBA8Raster: Sendable {
    package let width: Int
    package let height: Int
    package let pixels: [SIMD4<UInt8>]

    package subscript(x: Int, y: Int) -> SIMD4<UInt8> {
        precondition((0..<width).contains(x) && (0..<height).contains(y))
        return pixels[y * width + x]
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
        guard width > 0, height > 0 else { throw .invalidDimensions(width: width, height: height) }
        let space = try namedColorSpace(colorSpace)
        guard bitsPerComponent > 0,
            let context = unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo)
        else {
            throw .bitmapCreationFailed(width: width, height: height, bitsPerComponent: bitsPerComponent, bitmapInfo: bitmapInfo, colorSpace: colorSpace as String)
        }
        context.setBlendMode(.copy)
        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setBlendMode(.normal)
        drawing(context)
        guard let image = context.makeImage() else { throw .imageCreationFailed }
        return image
    }

    package static func grayscaleBands(_ count: Int, width: Int, height: Int, colorSpace: CFString = CGColorSpace.sRGB) throws(CGImageFixtureError) -> CGImage {
        guard count >= 2, count <= height else { throw .invalidBandCount(count: count, height: height) }
        return try bitmap(width: width, height: height, colorSpace: colorSpace) { context in
            (0..<count).forEach { band in
                let lower = count.dividingFullWidth(height.multipliedFullWidth(by: band)).quotient
                let upper = count.dividingFullWidth(height.multipliedFullWidth(by: band + 1)).quotient
                let gray = CGFloat(band) / CGFloat(count - 1)
                context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
                context.fill(CGRect(x: 0, y: lower, width: width, height: upper - lower))
            }
        }
    }

    package func premultipliedRGBA8(in colorSpace: CFString) throws(CGImageFixtureError) -> RGBA8Raster {
        let width = self.width
        let height = self.height
        let bytesPerPixel = MemoryLayout<SIMD4<UInt8>>.stride
        guard width > 0, height > 0, width <= Int.max / bytesPerPixel / height else { throw .invalidDimensions(width: width, height: height) }
        let space = try Self.namedColorSpace(colorSpace)
        guard space.model == .rgb else { throw .nonRGBColorSpace(name: colorSpace as String) }
        let layout = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * height)
        try pixels.withUnsafeMutableBufferPointer { buffer throws(CGImageFixtureError) in
            guard let context = unsafe CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: UInt8.bitWidth, bytesPerRow: width * bytesPerPixel, space: space, bitmapInfo: layout)
            else {
                throw .bitmapCreationFailed(width: width, height: height, bitsPerComponent: UInt8.bitWidth, bitmapInfo: layout, colorSpace: colorSpace as String)
            }
            context.contentToneMappingInfo = .none
            context.setBlendMode(.copy)
            context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return RGBA8Raster(width: width, height: height, pixels: pixels)
    }

    private static func namedColorSpace(_ name: CFString) throws(CGImageFixtureError) -> CGColorSpace {
        guard let space = CGColorSpace(name: name) else { throw .invalidColorSpace(name: name as String) }
        return space
    }
}
