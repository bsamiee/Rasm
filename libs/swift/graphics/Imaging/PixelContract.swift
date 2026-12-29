public import Color
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import ImagingLayout
public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColorRole: CaseIterable, Hashable, Sendable {
    case working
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

    public var name: CFString { traits.name }
    public var gamut: Gamut { traits.gamut }
    public var displayEncoding: shading_color_encoding { .init(primaries: traits.primaries, transfer: self == linear ? .linear : .srgb) }
    public var linear: Self { traits.linear }
    public var cgColorSpace: CGColorSpace? { CGColorSpace(name: name) }

    private var traits: (name: CFString, gamut: Gamut, primaries: shading_color_primaries, linear: Self) {
        switch self {
        case .extendedLinearDisplayP3: (CGColorSpace.extendedLinearDisplayP3, .displayP3, .display_p3, .extendedLinearDisplayP3)
        case .displayP3: (CGColorSpace.displayP3, .displayP3, .display_p3, .extendedLinearDisplayP3)
        case .extendedLinearSRGB: (CGColorSpace.extendedLinearSRGB, .sRGB, .rec709, .extendedLinearSRGB)
        case .extendedSRGB: (CGColorSpace.extendedSRGB, .sRGB, .rec709, .extendedLinearSRGB)
        case .sRGB: (CGColorSpace.sRGB, .sRGB, .rec709, .extendedLinearSRGB)
        case .extendedLinearBT2020: (CGColorSpace.extendedLinearITUR_2020, .rec2020, .rec2020, .extendedLinearBT2020)
        }
    }

    public func stored(in format: MTLPixelFormat) -> Self { format.appliesSRGBTransfer ? linear : self }
}

public enum DynamicRangeMode: Hashable, Sendable {
    case sdr
    case edr(headroom: Float)

    public var isExtended: Bool { self != .sdr }

    public var effectiveHeadroom: Float {
        switch self {
        case .edr(let headroom) where headroom.isFinite: max(headroom, 1)
        case .sdr, .edr: 1
        }
    }
}

public enum HighlightMapping: Sendable {
    case clip(peakHeadroom: Float? = nil)
    case compress(sourceHeadroom: Float? = nil, peakHeadroom: Float? = nil)

    func peaks(from input: Float? = nil, to output: Float = 1) throws(RenderingError) -> (source: Float, destination: Float) {
        let allowed: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
        let (source, destination): (Float?, Float) =
            switch (self, input) {
            case (.clip(let peak), _): (nil, peak ?? output)
            case (.compress(nil, _), nil): throw RenderingError.unmet(.requiredInput)
            case (.compress(let stated, let peak), _): (stated ?? input, peak ?? output)
            }
        try RenderingError.require((source.map { allowed.contains($0) } ?? true) && allowed.contains(destination), .headroom(allowed))
        return (source ?? 0, source.map { $0 <= destination ? 0 : destination } ?? destination)
    }
}

public struct PixelContract: Hashable, Sendable {
    public static let sdr = Self(dynamicRange: .sdr)
    public static let edr = Self(dynamicRange: .edr(headroom: 2.0))

    public let dynamicRange: DynamicRangeMode
    public let drawablePixelFormat: MTLPixelFormat
    public let drawableColorSpace: PixelColorSpace
    public let isDeep: Bool

    public init(dynamicRange: DynamicRangeMode = .sdr, prefersDisplayP3: Bool = true, isOpaque: Bool = false, isDeep: Bool = false) {
        let space: PixelColorSpace = prefersDisplayP3 ? .displayP3 : .sRGB
        self.init(
            drawablePixelFormat: dynamicRange.isExtended ? .rgba16Float : isOpaque ? .bgr10a2Unorm : .bgra8Unorm, colorSpace: dynamicRange.isExtended ? space.linear : space,
            dynamicRange: dynamicRange, isDeep: isDeep)
    }

    public init(drawablePixelFormat: MTLPixelFormat, colorSpace: PixelColorSpace, dynamicRange: DynamicRangeMode, isDeep: Bool = false) {
        self.dynamicRange = dynamicRange.isExtended ? .edr(headroom: dynamicRange.effectiveHeadroom) : .sdr
        self.drawablePixelFormat = drawablePixelFormat
        self.drawableColorSpace = colorSpace
        self.isDeep = isDeep
    }

    public init(keeping layout: BitmapLayout) { self.init(isDeep: layout.needsFullPrecision) }

    public var prefersDisplayP3: Bool { drawableColorSpace.linear == .extendedLinearDisplayP3 }

    func covering(headroom: Float) -> Self {
        headroom > dynamicRange.effectiveHeadroom ? Self(drawablePixelFormat: drawablePixelFormat, colorSpace: drawableColorSpace, dynamicRange: .edr(headroom: headroom), isDeep: isDeep) : self
    }

    // --- [FORMATS]

    var workingLayout: BitmapLayout { isDeep ? .rgba32Float : .rgba16Float }

    private func storage(for role: ColorRole) -> (format: MTLPixelFormat, space: PixelColorSpace?) {
        switch role {
        case .working: (workingLayout.metalFormat, drawableColorSpace.linear)
        case .drawable: (drawablePixelFormat, drawableColorSpace)
        case .mask: (.r8Unorm, nil)
        }
    }

    public func pixelFormat(for role: ColorRole) -> MTLPixelFormat { storage(for: role).format }

    public func pixelColorSpace(for role: ColorRole) -> PixelColorSpace? { storage(for: role).space }

    public func ciFormat(for role: ColorRole) -> CIFormat {
        let format = pixelFormat(for: role)
        return format == .bgr10a2Unorm ? .RGB10 : format.bitmap?.format ?? .RGBAh
    }

    public func alphaMode(for role: ColorRole) -> CIRenderDestinationAlphaMode { role == .mask ? .none : .premultiplied }

    public func colorSpace(for role: ColorRole) throws(RenderingError) -> CGColorSpace? {
        try pixelColorSpace(for: role).map { space throws(RenderingError) in
            switch space.cgColorSpace {
            case let cgSpace?: cgSpace
            case nil: throw .unavailable(.colorSpace(space.name as String))
            }
        }
    }

    // --- [RENDERING]

    public func mapHighlights(_ image: CIImage, using mapping: HighlightMapping) throws(RenderingError) -> CIImage {
        switch mapping {
        case .clip(let peak):
            let ceiling = CGFloat((peak.map(DynamicRangeMode.edr) ?? dynamicRange).effectiveHeadroom)
            let clamp = CIFilter.colorClamp()
            clamp.inputImage = image
            clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
            clamp.maxComponents = CIVector(x: ceiling, y: ceiling, z: ceiling, w: 1)
            return clamp.outputImage ?? image
        case .compress:
            let peaks = try mapping.peaks(from: image.contentHeadroom, to: dynamicRange.effectiveHeadroom)
            switch peaks.destination {
            case 0: return image
            default:
                let filter = CIFilter.toneMapHeadroom()
                filter.inputImage = image
                filter.sourceHeadroom = peaks.source
                filter.targetHeadroom = peaks.destination
                switch filter.outputImage {
                case let output?: return output
                case nil: throw .renderFailed(nil)
                }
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
        let dither = CIFilter.dither()
        dither.inputImage = image
        dither.intensity = 0.5 / Float((1 << min(max(bitDepth, 6), 16)) - 1)
        return dither.outputImage ?? image
    }

    public func configureDestination(_ destination: CIRenderDestination, for role: ColorRole, dithered: Bool = true) throws(RenderingError) {
        destination.isFlipped = true
        destination.alphaMode = alphaMode(for: role)
        destination.colorSpace = try colorSpace(for: role)
        let standard = role == .drawable && !dynamicRange.isExtended
        destination.isDithered = dithered && standard
        destination.isClamped = standard || role == .mask
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_color_pixel {
    public init(space: PixelColorSpace, alpha: shading_color_alpha = .premultiplied) { self.init(encoding: space.displayEncoding, alpha: alpha) }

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
    public var appliesSRGBTransfer: Bool { imaging_pixel_layout(format: self, options: []).srgb }

    package func canFilter(on device: any MTLDevice) -> Bool {
        let layout = imaging_pixel_layout(format: self, options: [])
        return layout.sampled == .float && (layout.component != .float || device.supports32BitFloatFiltering)
    }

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
