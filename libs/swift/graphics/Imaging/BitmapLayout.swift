public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Foundation
@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct BitmapLayout: Hashable, Sendable {
    public enum Depth: CaseIterable, Hashable, Sendable {
        case byte
        case short
        case half
        case float

        package init(bits: Int, isFloating: Bool) {
            self =
                switch (bits, isFloating) {
                case (...8, false): .byte
                case (...16, false): .short
                case (...16, true): .half
                default: .float
                }
        }
    }

    public static let rgba8 = Self(.byte)
    public static let rgba16 = Self(.short)
    public static let rgba16Float = Self(.half)
    public static let rgba32Float = Self(.float)

    public var depth: Depth
    public var isGray: Bool
    public var isOpaque: Bool

    public init(_ depth: Depth, isGray: Bool = false, isOpaque: Bool = false) { (self.depth, self.isGray, self.isOpaque) = (depth, isGray, isOpaque) }

    package init(holding image: CIImage) {
        let picture = image.cgImage
        self.init(
            Depth(bits: picture?.bitsPerComponent ?? UInt8.bitWidth, isFloating: picture?.bitmapInfo.component == .float || image.contentHeadroom > 1),
            isGray: picture?.colorSpace?.model == .monochrome, isOpaque: image.isOpaque)
    }

    // --- [STORAGE]

    public var isFloating: Bool { depth == .half || depth == .float }
    public var bitsPerComponent: Int { traits.bits }
    public var bytesPerPixel: Int { channels.count * traits.bits / UInt8.bitWidth }
    public var bitmapInfo: CGBitmapInfo { CGBitmapInfo(alpha: channels.alpha, component: isFloating ? .float : .integer, byteOrder: traits.order) }

    public var ciFormat: CIFormat {
        switch (isGray, isOpaque) {
        case (false, _): traits.color
        case (true, false): traits.gray
        case (true, true): traits.opaqueGray
        }
    }

    package var metalFormat: MTLPixelFormat {
        switch (depth, isGray && isOpaque) {
        case (.byte, true): .r8Unorm
        case (.byte, false): .rgba8Unorm
        case (.short, true): .r16Unorm
        case (.short, false): .rgba16Unorm
        case (.half, true): .r16Float
        case (.half, false): .rgba16Float
        case (.float, true): .r32Float
        case (.float, false): .rgba32Float
        }
    }

    private var channels: (count: Int, alpha: CGImageAlphaInfo) {
        switch (isGray, isOpaque) {
        case (false, false): (4, .premultipliedLast)
        case (false, true): (4, .noneSkipLast)
        case (true, false): (2, .premultipliedLast)
        case (true, true): (1, .none)
        }
    }

    private var traits: (bits: Int, order: CGImageByteOrderInfo, color: CIFormat, gray: CIFormat, opaqueGray: CIFormat) {
        switch depth {
        case .byte: (8, .orderDefault, .RGBA8, .LA8, .L8)
        case .short: (16, .order16Little, .RGBA16, .LA16, .L16)
        case .half: (16, .order16Little, .RGBAh, .LAh, .Lh)
        case .float: (32, .order32Little, .RGBAf, .LAf, .Lf)
        }
    }

    // --- [COLOR]

    var colorSpace: CGColorSpace {
        let name =
            switch (isGray, isFloating) {
            case (false, false): CGColorSpace.displayP3
            case (false, true): CGColorSpace.extendedLinearDisplayP3
            case (true, false): CGColorSpace.genericGrayGamma2_2
            case (true, true): CGColorSpace.extendedLinearGray
            }
        return CGColorSpace(name: name) ?? (isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB())
    }

    public func covering(_ range: DynamicRangeMode?) -> Self {
        var layout = self
        layout.depth =
            switch (range?.isExtended, isFloating) {
            case (true?, false): .half
            case (false?, true): .short
            case (nil, _), (true?, true), (false?, false): depth
            }
        return layout
    }

    // --- [BITMAPS]

    func image(of pixels: Data, width: Int, height: Int, in space: CGColorSpace) -> CGImage? {
        CGDataProvider(data: pixels as CFData).flatMap { provider in
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: bitsPerComponent, bitsPerPixel: bytesPerPixel * UInt8.bitWidth, bytesPerRow: width * bytesPerPixel, space: space,
                bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }
}
