internal import Accelerate
package import CoreFoundation
package import CoreGraphics
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    package static func bitmap(
        width: Int, height: Int, colorSpace: CFString = CGColorSpace.sRGB, bitmapInfo: CGBitmapInfo = .init(alpha: .premultipliedFirst, byteOrder: .order32Little),
        bitsPerComponent: Int = UInt8.bitWidth, fill: CGColor = .clear, drawing: (CGContext) -> Void = { _ in }
    ) throws -> CGImage {
        let space = try #require(CGColorSpace(name: colorSpace))
        let bitmap = unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo)
        let context = try #require(bitmap)
        context.setBlendMode(.copy)
        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setBlendMode(.normal)
        drawing(context)
        return try #require(context.makeImage())
    }

    package static func grayscaleBands(_ count: Int, width: Int, height: Int, colorSpace: CFString = CGColorSpace.sRGB) throws -> CGImage {
        try #require(count >= 2 && count <= height)
        return try bitmap(width: width, height: height, colorSpace: colorSpace) { context in
            (0..<count).forEach { band in
                let top = band * height / count
                let bottom = (band + 1) * height / count
                context.setFillColor(gray: CGFloat(band) / CGFloat(count - 1), alpha: 1)
                context.fill(CGRect(x: 0, y: top, width: width, height: bottom - top))
            }
        }
    }

    package func rgba8(in colorSpace: CFString = CGColorSpace.displayP3) throws -> [UInt8] {
        let space = try #require(CGColorSpace(name: colorSpace))
        let layout = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        return switch unsafe vImage_CGImageFormat(bitsPerComponent: UInt8.bitWidth, bitsPerPixel: UInt32.bitWidth, colorSpace: space, bitmapInfo: layout) {
        case var format?: try unsafe vImage.PixelBuffer<vImage.Interleaved8x4>(cgImage: self, cgImageFormat: &format).array
        case nil: throw vImage.Error.invalidImageFormat
        }
    }
}
