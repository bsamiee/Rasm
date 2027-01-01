public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering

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

    package init(holding image: CGImage) {
        self.init(
            Depth(bits: image.bitsPerComponent, isFloating: image.bitmapInfo.component == .float), isGray: image.colorSpace?.base.model == .monochrome,
            isOpaque: [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo))
    }

    package init(holding image: CIImage) { self = image.cgImage.map { bitmap in Self(holding: bitmap) } ?? Self(.half, isOpaque: image.isOpaque) }

    // --- [STORAGE]

    public var isFloating: Bool { depth == .half || depth == .float }
    var needsFullPrecision: Bool { depth == .short || depth == .float }
    public var bitsPerComponent: Int { traits.bits }
    public var bytesPerPixel: Int { channels.count * traits.bits / UInt8.bitWidth }
    public var bitmapInfo: CGBitmapInfo { CGBitmapInfo(alpha: channels.alpha, component: isFloating ? .float : .integer, byteOrder: traits.order) }

    public var ciFormat: CIFormat { channels.image }
    package var metalFormat: MTLPixelFormat { channels.metal }

    private var channels: (count: Int, alpha: CGImageAlphaInfo, image: CIFormat, metal: MTLPixelFormat) {
        let formats = traits
        return switch (isGray, isOpaque) {
        case (false, false): (4, .premultipliedLast, formats.color, formats.rgba)
        case (false, true): (4, .noneSkipLast, formats.opaqueColor, formats.rgba)
        case (true, false): (2, .premultipliedLast, formats.gray, formats.rgba)
        case (true, true): (1, .none, formats.opaqueGray, formats.single)
        }
    }

    private var traits: (bits: Int, order: CGImageByteOrderInfo, color: CIFormat, opaqueColor: CIFormat, gray: CIFormat, opaqueGray: CIFormat, single: MTLPixelFormat, rgba: MTLPixelFormat) {
        switch depth {
        case .byte: (UInt8.bitWidth, .orderDefault, .RGBA8, .RGBX8, .LA8, .L8, .r8Unorm, .rgba8Unorm)
        case .short: (UInt16.bitWidth, .order16Little, .RGBA16, .RGBX16, .LA16, .L16, .r16Unorm, .rgba16Unorm)
        case .half: (UInt16.bitWidth, .order16Little, .RGBAh, .rgbXh, .LAh, .Lh, .r16Float, .rgba16Float)
        case .float: (UInt32.bitWidth, .order32Little, .RGBAf, .rgbXf, .LAf, .Lf, .r32Float, .rgba32Float)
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

    var floating: Self { Self(needsFullPrecision ? .float : .half, isGray: isGray, isOpaque: isOpaque) }

    public func covering(_ range: DynamicRangeMode?) -> Self {
        switch range {
        case .edr?: floating
        case .sdr? where isFloating: Self(.short, isGray: isGray, isOpaque: isOpaque)
        default: self
        }
    }

    func holdsHighlights(in space: CGColorSpace) -> Bool { isFloating || CGColorSpaceUsesITUR_2100TF(space) }

    // --- [BITMAPS]

    public func context(width: Int, height: Int, in space: CGColorSpace) throws(RenderingError) -> CGContext {
        let space = space.base
        try RenderingError.require(space.supportsOutput && space.model == (isGray ? .monochrome : .rgb), .unsupported, at: "colorSpace", stating: "The bitmap cannot draw in this color space")
        try RenderingError.require(width > 0 && height > 0 && width <= Int.max / bytesPerPixel / height, .region)
        let context = unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent, bytesPerRow: width * bytesPerPixel, space: space, bitmapInfo: bitmapInfo)
        return try RenderingError.require(context, or: .unavailable(.bitmapContext(width: width, height: height)))
    }

    func image(of pixels: Data, width: Int, height: Int, in space: CGColorSpace) -> CGImage? {
        CGDataProvider(data: pixels as CFData).flatMap { provider in
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: bitsPerComponent, bitsPerPixel: bytesPerPixel * UInt8.bitWidth, bytesPerRow: width * bytesPerPixel, space: space,
                bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGColorSpace { var base: CGColorSpace { model == .indexed ? baseColorSpace ?? self : self } }

extension CIFormat {
    var bytesPerPixel: Int? {
        switch self {
        case .A8, .R8, .L8: 1
        case .A16, .Ah, .R16, .Rh, .L16, .Lh, .RG8, .LA8: 2
        case .ARGB8, .BGRA8, .RGBA8, .RGBX8, .ABGR8, .RGB10, .Af, .Rf, .Lf, .RG16, .RGh, .LA16, .LAh: 4
        case .RGBA16, .RGBX16, .RGBAh, .rgbXh, .RGf, .LAf: 8
        case .RGBAf, .rgbXf: 16
        default: nil
        }
    }
}

extension MTLPixelFormat {
    var bitmap: (format: CIFormat, depth: BitmapLayout.Depth)? {
        switch self {
        case .a8Unorm: (.A8, .byte)
        case .r8Unorm, .r8Unorm_srgb: (.R8, .byte)
        case .r16Unorm: (.R16, .short)
        case .r16Float: (.Rh, .half)
        case .r32Float: (.Rf, .float)
        case .rg8Unorm, .rg8Unorm_srgb: (.RG8, .byte)
        case .rg16Unorm: (.RG16, .short)
        case .rg16Float: (.RGh, .half)
        case .rg32Float: (.RGf, .float)
        case .rgba8Unorm, .rgba8Unorm_srgb: (.RGBA8, .byte)
        case .bgra8Unorm, .bgra8Unorm_srgb: (.BGRA8, .byte)
        case .rgba16Unorm: (.RGBA16, .short)
        case .rgba16Float: (.RGBAh, .half)
        case .rgba32Float: (.RGBAf, .float)
        default: nil
        }
    }
}
