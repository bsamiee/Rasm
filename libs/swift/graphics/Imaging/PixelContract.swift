public import Color
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import ImagingLayout
public import Metal
public import Rendering
public import ShadingLayout

// --- [VALUES] --------------------------------------------------------------------------

enum ImagingContextCache {
    static let renders = FrameSchedule(depth: 3, limit: .seconds(10), access: .process)
    private static let software = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) != true
    static let linearSRGBSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    static let displayP3 = context(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
    private static let deepDisplayP3 = context(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3), format: .RGBAf)
    static let linearSRGBUnpremultiplied = linearSRGBSpace.map { space in context(space, premultiplied: false) }

    static func displayP3(for layout: StreamingPixelLayout) -> CIContext {
        switch layout {
        case .rgba8, .rgba16Float: displayP3
        case .rgba16, .rgba32Float: deepDisplayP3
        }
    }

    private static func context(_ space: CGColorSpace?, format: CIFormat = .RGBAh, premultiplied: Bool = true) -> CIContext {
        let options: [CIContextOption: Any?] = [
            .workingColorSpace: space, .workingFormat: format.rawValue, .cacheIntermediates: false, .useSoftwareRenderer: software, .outputPremultiplied: premultiplied
        ]
        return CIContext(options: options.compactMapValues { $0 })
    }
}

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorRole: CaseIterable, Hashable, Sendable {
    case working
    case intermediate
    case drawable
    case mask
}

public enum PixelColorSpace: CaseIterable, Hashable, Sendable {
    case extendedLinearDisplayP3
    case displayP3
    case extendedLinearSRGB
    case extendedSRGB
    case sRGB
    case extendedLinearBT2020

    public var name: CFString {
        switch self {
        case .extendedLinearDisplayP3: CGColorSpace.extendedLinearDisplayP3
        case .displayP3: CGColorSpace.displayP3
        case .extendedLinearSRGB: CGColorSpace.extendedLinearSRGB
        case .extendedSRGB: CGColorSpace.extendedSRGB
        case .sRGB: CGColorSpace.sRGB
        case .extendedLinearBT2020: CGColorSpace.extendedLinearITUR_2020
        }
    }

    public var cgColorSpace: CGColorSpace? { CGColorSpace(name: name) }

    public var gamut: Gamut {
        switch self {
        case .extendedLinearSRGB, .extendedSRGB, .sRGB: .sRGB
        case .extendedLinearDisplayP3, .displayP3: .displayP3
        case .extendedLinearBT2020: .rec2020
        }
    }

    public var displayEncoding: shading_color_encoding {
        switch self {
        case .extendedLinearSRGB: .init(primaries: .rec709, transfer: .linear)
        case .extendedLinearDisplayP3: .init(primaries: .display_p3, transfer: .linear)
        case .displayP3: .init(primaries: .display_p3, transfer: .srgb)
        case .extendedSRGB, .sRGB: .init(primaries: .rec709, transfer: .srgb)
        case .extendedLinearBT2020: .init(primaries: .rec2020, transfer: .linear)
        }
    }

    public var linear: Self {
        switch self {
        case .extendedLinearSRGB, .extendedSRGB, .sRGB: .extendedLinearSRGB
        case .extendedLinearDisplayP3, .displayP3: .extendedLinearDisplayP3
        case .extendedLinearBT2020: .extendedLinearBT2020
        }
    }

    public func stored(in format: MTLPixelFormat) -> Self { format.appliesSRGBTransfer ? linear : self }
}

public enum DynamicRangeMode: Hashable, Sendable {
    case sdr
    case edr(headroom: Float)

    public var isExtended: Bool {
        switch self {
        case .sdr: false
        case .edr: true
        }
    }

    public var effectiveHeadroom: Float {
        switch self {
        case .sdr: 1.0
        case .edr(let headroom): Self.clampedHeadroom(headroom)
        }
    }

    fileprivate var normalized: Self {
        switch self {
        case .sdr: .sdr
        case .edr(let headroom): .edr(headroom: Self.clampedHeadroom(headroom))
        }
    }

    fileprivate static func clampedHeadroom(_ headroom: Float) -> Float { headroom.isFinite ? max(headroom, 1.0) : 1.0 }
}

public enum HighlightMapping: Sendable {
    case clip(peakHeadroom: Float? = nil)
    case compress(sourceHeadroom: Float? = nil, peakHeadroom: Float? = nil)
}

public struct PixelContract: Hashable, Sendable {
    public static let sdr = Self(dynamicRange: .sdr)
    public static let edr = Self(dynamicRange: .edr(headroom: 2.0))

    public let dynamicRange: DynamicRangeMode
    public let drawablePixelFormat: MTLPixelFormat
    public let drawableColorSpace: PixelColorSpace

    public init(dynamicRange: DynamicRangeMode = .sdr, prefersDisplayP3: Bool = true, isOpaque: Bool = false) {
        let space: PixelColorSpace = prefersDisplayP3 ? .displayP3 : .sRGB
        self.init(
            drawablePixelFormat: dynamicRange.isExtended ? .rgba16Float : isOpaque ? .bgr10a2Unorm : .bgra8Unorm, colorSpace: dynamicRange.isExtended ? space.linear : space, dynamicRange: dynamicRange
        )
    }

    public init(drawablePixelFormat: MTLPixelFormat, colorSpace: PixelColorSpace, dynamicRange: DynamicRangeMode) {
        self.dynamicRange = dynamicRange.normalized
        self.drawablePixelFormat = drawablePixelFormat
        self.drawableColorSpace = colorSpace
    }

    public var prefersDisplayP3: Bool { drawableColorSpace.linear == .extendedLinearDisplayP3 }

    // --- [FORMATS]

    public func pixelFormat(for role: ColorRole) -> MTLPixelFormat {
        switch role {
        case .working, .intermediate: .rgba16Float
        case .drawable: drawablePixelFormat
        case .mask: .r8Unorm
        }
    }

    public func ciFormat(for role: ColorRole) -> CIFormat {
        let format = pixelFormat(for: role)
        return format == .bgr10a2Unorm ? .RGB10 : format.bitmapFormat ?? .RGBAh
    }

    public func alphaMode(for role: ColorRole) -> CIRenderDestinationAlphaMode { role == .mask ? .none : .premultiplied }

    public func pixelColorSpace(for role: ColorRole) -> PixelColorSpace? {
        switch role {
        case .working, .intermediate: drawableColorSpace.linear
        case .drawable: drawableColorSpace
        case .mask: nil
        }
    }

    public func colorSpace(for role: ColorRole) throws(RenderingError) -> CGColorSpace? {
        try pixelColorSpace(for: role).map { space throws(RenderingError) in
            switch space.cgColorSpace {
            case let cgSpace?: cgSpace
            case nil: throw .unavailable(.colorSpace(space.name as String))
            }
        }
    }

    // --- [RENDERING]

    public func normalizedHDRImage(_ image: CIImage, peakHeadroom: Float? = nil) -> CIImage {
        let ceiling = CGFloat(peakHeadroom.map(DynamicRangeMode.clampedHeadroom) ?? dynamicRange.effectiveHeadroom)
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = image
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp.maxComponents = CIVector(x: ceiling, y: ceiling, z: ceiling, w: 1)
        return clamp.outputImage ?? image
    }

    public func mapHighlights(_ image: CIImage, using mapping: HighlightMapping) throws(RenderingError) -> CIImage {
        switch mapping {
        case .clip(let peak): return normalizedHDRImage(image, peakHeadroom: peak)
        case .compress(let source, let peak):
            let sourceHeadroom = source ?? image.contentHeadroom
            let targetHeadroom = peak ?? dynamicRange.effectiveHeadroom
            let headroom: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
            try RenderingError.require(headroom.contains(sourceHeadroom) && headroom.contains(targetHeadroom), .headroom(headroom))
            switch (sourceHeadroom, targetHeadroom) {
            case (let source, let target) where target < source:
                let filter = CIFilter.toneMapHeadroom()
                filter.inputImage = image
                filter.sourceHeadroom = source
                filter.targetHeadroom = target
                return switch filter.outputImage {
                case let output?: output
                case nil: throw RenderingError.renderFailed(nil)
                }
            default: return image
            }
        }
    }

    func outputImage(_ image: CIImage, for role: ColorRole, highlights: HighlightMapping?) throws(RenderingError) -> CIImage {
        let source = image.contentHeadroom
        let mapping: HighlightMapping? =
            switch (highlights, role) {
            case (let explicit?, _): explicit
            case (nil, .drawable) where source.isFinite && source > dynamicRange.effectiveHeadroom: .compress(sourceHeadroom: source)
            case (nil, .drawable) where !dynamicRange.isExtended && !(source >= 1): .clip()
            default: nil
            }
        return try mapping.map { mode throws(RenderingError) in try mapHighlights(image, using: mode) } ?? image
    }

    public func dithered(_ image: CIImage, bitDepth: Int = 10) -> CIImage {
        let clampedBits = min(max(bitDepth, 6), 16)
        let levelCount: Int = (1 << clampedBits) - 1
        let quantum: Float = 1.0 / Float(levelCount)
        let dither = CIFilter.dither()
        dither.inputImage = image
        dither.intensity = quantum * 0.5
        return dither.outputImage ?? image
    }

    public func configureDestination(_ destination: CIRenderDestination, for role: ColorRole, dithered: Bool = true) throws(RenderingError) {
        destination.isFlipped = true
        destination.alphaMode = alphaMode(for: role)
        destination.colorSpace = try colorSpace(for: role)
        destination.isDithered = dithered && role == .drawable && !dynamicRange.isExtended
        destination.isClamped = (role == .drawable && !dynamicRange.isExtended) || role == .mask
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_pixel_encoding {
    public init(space: PixelColorSpace, alpha: metal_pixel_alpha = .premultiplied) { self.init(encoding: space.displayEncoding, alpha: alpha) }

    public init?(contract: PixelContract, role: ColorRole) {
        switch contract.pixelColorSpace(for: role) {
        case let space?: self.init(space: space)
        case nil: return nil
        }
    }

    public func stored(in format: MTLPixelFormat) -> Self { format.appliesSRGBTransfer ? Self(encoding: encoding.linear, alpha: alpha) : self }
}

extension shading_color_encoding {
    public var linear: Self { Self(primaries: primaries, transfer: .linear) }

    public static func == (left: Self, right: Self) -> Bool { left.primaries == right.primaries && left.transfer == right.transfer }
}

extension MTLPixelFormat {
    public var appliesSRGBTransfer: Bool { pixel_layout(format: self, options: []).srgb }

    var bitmapFormat: CIFormat? {
        switch self {
        case .a8Unorm: .A8
        case .r8Unorm, .r8Unorm_srgb: .R8
        case .r16Unorm: .R16
        case .r16Float: .Rh
        case .r32Float: .Rf
        case .rg8Unorm, .rg8Unorm_srgb: .RG8
        case .rg16Unorm: .RG16
        case .rg16Float: .RGh
        case .rg32Float: .RGf
        case .rgba8Unorm, .rgba8Unorm_srgb: .RGBA8
        case .bgra8Unorm, .bgra8Unorm_srgb: .BGRA8
        case .rgba16Unorm: .RGBA16
        case .rgba16Float: .RGBAh
        case .rgba32Float: .RGBAf
        default: nil
        }
    }
}

extension CGRect {
    var hasFinitePixels: Bool { !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    package func finitePixelExtent() throws(RenderingError) -> (integral: CGRect, width: Int, height: Int) {
        switch hasFinitePixels {
        case true: ()
        case false: throw .unmet(.region)
        }
        let rounded = integral
        return switch (Int(exactly: rounded.width), Int(exactly: rounded.height)) {
        case (let width?, let height?) where width > 0 && height > 0 && rounded.hasFinitePixels: (rounded, width, height)
        default: throw .unmet(.region)
        }
    }
}
