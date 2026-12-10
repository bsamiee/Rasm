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

    fileprivate static func clampedHeadroom(_ headroom: Float) -> Float {
        headroom.isFinite ? max(headroom, 1.0) : 1.0
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ColorContract: Hashable, Sendable {
    // --- [CONSTANTS]

    public static let sdr = Self(dynamicRange: .sdr)
    public static let edr = Self(dynamicRange: .edr(headroom: 2.0))

    // --- [PROPERTIES]

    public let dynamicRange: DynamicRangeMode
    public let prefersDisplayP3: Bool

    public init(dynamicRange: DynamicRangeMode = .sdr, prefersDisplayP3: Bool = true) {
        self.dynamicRange = dynamicRange.normalized
        self.prefersDisplayP3 = prefersDisplayP3
    }

    // --- [FORMATS]

    public func pixelFormat(for role: ColorRole) -> MTLPixelFormat {
        formats(for: role).pixel
    }

    public func ciFormat(for role: ColorRole) -> CIFormat {
        formats(for: role).ci
    }

    private func formats(for role: ColorRole) -> (pixel: MTLPixelFormat, ci: CIFormat) {
        switch (role, dynamicRange.isExtended) {
            case (.working, _), (.intermediate, _): (.rgba16Float, .RGBAh)
            case (.drawable, false): (.bgr10a2Unorm, .RGB10)
            case (.drawable, true): (.rgba16Float, .RGBAh)
            case (.mask, _): (.r8Unorm, .R8)
        }
    }

    public func alphaMode(for role: ColorRole) -> CIRenderDestinationAlphaMode {
        switch role {
            case .mask: .none
            case .working, .intermediate, .drawable: .premultiplied
        }
    }

    public func colorSpaceName(for role: ColorRole) -> CFString? {
        switch (role, dynamicRange.isExtended, prefersDisplayP3) {
            case (.mask, _, _): nil
            case (.working, _, true), (.intermediate, _, true), (.drawable, true, true):
                CGColorSpace.extendedLinearDisplayP3
            case (.working, _, false), (.intermediate, _, false), (.drawable, true, false):
                CGColorSpace.extendedLinearSRGB
            case (.drawable, false, true):
                CGColorSpace.displayP3
            case (.drawable, false, false):
                CGColorSpace.sRGB
        }
    }

    public func colorSpace(for role: ColorRole) throws(ImagingError) -> CGColorSpace? {
        guard let name = colorSpaceName(for: role) else { return nil }
        guard let space = CGColorSpace(name: name) else {
            throw ImagingError(subject: String(name), reason: .colorSpaceUnavailable(String(name)))
        }
        return space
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

    public func configureDestination(
        _ destination: CIRenderDestination,
        for role: ColorRole,
        dithered: Bool = true,
    ) throws(ImagingError) {
        destination.isFlipped = true
        destination.alphaMode = alphaMode(for: role)
        destination.colorSpace = try colorSpace(for: role)
        destination.isDithered = dithered && role == .drawable && !dynamicRange.isExtended
        destination.isClamped = (role == .drawable && !dynamicRange.isExtended) || role == .mask
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

enum ImagingContextCache {
    static let sharedContext: CIContext = {
        let options: [CIContextOption: Any] =
            CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3).map { space in
                [.workingColorSpace: space, .cacheIntermediates: false]
            } ?? [.cacheIntermediates: false]
        return CIContext(options: options)
    }()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    var isFiniteNonEmpty: Bool {
        !isNull && !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0
    }

    func finitePixelExtent(subject: String) throws(ImagingError) -> (integral: CGRect, width: Int, height: Int) {
        guard isFiniteNonEmpty else {
            throw ImagingError(subject: subject, reason: .invalidDimension(width: 0, height: 0))
        }
        let rounded = integral
        let maxDimension = CGFloat(Int.max)
        guard
            rounded.width.isFinite,
            rounded.height.isFinite,
            rounded.width > 0,
            rounded.height > 0,
            rounded.width < maxDimension,
            rounded.height < maxDimension
        else {
            let reportedWidth = rounded.width.isFinite && rounded.width > 0 ? Int.max : 0
            let reportedHeight = rounded.height.isFinite && rounded.height > 0 ? Int.max : 0
            throw ImagingError(subject: subject, reason: .invalidDimension(width: reportedWidth, height: reportedHeight))
        }
        return (rounded, Int(rounded.width), Int(rounded.height))
    }
}
