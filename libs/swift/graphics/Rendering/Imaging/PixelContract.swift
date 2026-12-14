public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Metal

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

    public var name: CFString {
        switch self {
        case .extendedLinearDisplayP3: CGColorSpace.extendedLinearDisplayP3
        case .displayP3: CGColorSpace.displayP3
        case .extendedLinearSRGB: CGColorSpace.extendedLinearSRGB
        case .extendedSRGB: CGColorSpace.extendedSRGB
        case .sRGB: CGColorSpace.sRGB
        }
    }

    public var cgColorSpace: CGColorSpace? { CGColorSpace(name: name) }

    fileprivate var usesDisplayP3: Bool { self == .extendedLinearDisplayP3 || self == .displayP3 }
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

// --- [MODELS] --------------------------------------------------------------------------

public struct PixelContract: Hashable, Sendable {
    // --- [CONSTANTS]

    public static let sdr = Self(dynamicRange: .sdr)
    public static let edr = Self(dynamicRange: .edr(headroom: 2.0))

    // --- [PROPERTIES]

    public let dynamicRange: DynamicRangeMode
    public let prefersDisplayP3: Bool
    private let drawableOverride: Drawable?

    private struct Drawable: Hashable, Sendable {
        let pixelFormat: MTLPixelFormat
        let colorSpace: PixelColorSpace
    }

    public var drawablePixelFormat: MTLPixelFormat { pixelFormat(for: .drawable) }

    public var drawableColorSpace: PixelColorSpace {
        drawableOverride?.colorSpace ?? (dynamicRange.isExtended ? (prefersDisplayP3 ? .extendedLinearDisplayP3 : .extendedLinearSRGB) : (prefersDisplayP3 ? .displayP3 : .sRGB))
    }

    public init(dynamicRange: DynamicRangeMode = .sdr, prefersDisplayP3: Bool = true) {
        self.dynamicRange = dynamicRange.normalized
        self.prefersDisplayP3 = prefersDisplayP3
        self.drawableOverride = nil
    }

    public init(drawablePixelFormat: MTLPixelFormat, colorSpace: PixelColorSpace, dynamicRange: DynamicRangeMode) {
        self.dynamicRange = dynamicRange.normalized
        self.prefersDisplayP3 = colorSpace.usesDisplayP3
        self.drawableOverride = Drawable(pixelFormat: drawablePixelFormat, colorSpace: colorSpace)
    }

    // --- [FORMATS]

    public func pixelFormat(for role: ColorRole) -> MTLPixelFormat { traits(for: role).pixel }

    public func ciFormat(for role: ColorRole) -> CIFormat { traits(for: role).ci }

    public func alphaMode(for role: ColorRole) -> CIRenderDestinationAlphaMode { traits(for: role).alpha }

    public func colorSpaceName(for role: ColorRole) -> CFString? { traits(for: role).space?.name }

    private func traits(for role: ColorRole) -> (pixel: MTLPixelFormat, ci: CIFormat, alpha: CIRenderDestinationAlphaMode, space: PixelColorSpace?) {
        let linear: PixelColorSpace = prefersDisplayP3 ? .extendedLinearDisplayP3 : .extendedLinearSRGB
        return switch role {
        case .working, .intermediate: (.rgba16Float, .RGBAh, .premultiplied, linear)
        case .drawable:
            switch drawableOverride?.pixelFormat ?? (dynamicRange.isExtended ? .rgba16Float : .bgr10a2Unorm) {
            case .rgba16Float: (.rgba16Float, .RGBAh, .premultiplied, drawableColorSpace)
            case .bgra8Unorm: (.bgra8Unorm, .BGRA8, .premultiplied, drawableColorSpace)
            case .bgra8Unorm_srgb: (.bgra8Unorm_srgb, .BGRA8, .premultiplied, drawableColorSpace)
            case .rgba8Unorm: (.rgba8Unorm, .RGBA8, .premultiplied, drawableColorSpace)
            case .rgba8Unorm_srgb: (.rgba8Unorm_srgb, .RGBA8, .premultiplied, drawableColorSpace)
            case .bgr10a2Unorm: (.bgr10a2Unorm, .RGB10, .premultiplied, drawableColorSpace)
            case let format: (format, .RGBAh, .premultiplied, drawableColorSpace)
            }
        case .mask: (.r8Unorm, .R8, .none, nil)
        }
    }

    public func colorSpace(for role: ColorRole) throws(RenderingError) -> CGColorSpace? {
        try traits(for: role).space.map { space throws(RenderingError) in
            switch space.cgColorSpace {
            case let cgSpace?: cgSpace
            case nil: throw .init(.colorSpaceUnavailable(space))
            }
        }
    }

    // --- [OPERATIONS]

    public func normalizedHDRImage(_ image: CIImage, peakHeadroom: Float? = nil) -> CIImage {
        let ceiling = CGFloat(peakHeadroom.map(DynamicRangeMode.clampedHeadroom) ?? dynamicRange.effectiveHeadroom)
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = image
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp.maxComponents = CIVector(x: ceiling, y: ceiling, z: ceiling, w: 1)
        return clamp.outputImage ?? image
    }

    public func applySubLSBDithering(to image: CIImage, bitDepth: Int = 10) -> CIImage {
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

// --- [SERVICES] ------------------------------------------------------------------------

enum ImagingContextCache {
    private static let software = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) != true
    static let linearSRGBSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    static let displayP3 = context(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
    static let linearSRGBUnpremultiplied = linearSRGBSpace.map { space in context(space, premultiplied: false) }

    private static func context(_ space: CGColorSpace?, premultiplied: Bool = true) -> CIContext {
        let options: [CIContextOption: Any?] = [.workingColorSpace: space, .cacheIntermediates: false, .useSoftwareRenderer: software, .outputPremultiplied: premultiplied]
        return CIContext(options: options.compactMapValues { $0 })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    var hasFinitePixels: Bool { !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    func finitePixelExtent() throws(RenderingError) -> (integral: CGRect, width: Int, height: Int) {
        switch hasFinitePixels {
        case true: ()
        case false: throw .init(.unmet(.region))
        }
        let rounded = integral
        return switch (Int(exactly: rounded.width), Int(exactly: rounded.height)) {
        case (let width?, let height?) where width > 0 && height > 0 && rounded.hasFinitePixels: (rounded, width, height)
        default: throw .init(.unmet(.region))
        }
    }
}
