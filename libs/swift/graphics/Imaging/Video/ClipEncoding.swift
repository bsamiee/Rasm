internal import AVFoundation
internal import CoreGraphics
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import UniformTypeIdentifiers
internal import VideoToolbox

// --- [VALUES] --------------------------------------------------------------------------

private let referenceWhite: Float = 203
private let hlgPeak: Float = 1_000
private let containers: [AVFileType] = [.mov, .mp4, .m4v]

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ClipEncoding: Sendable {
    public enum Codec: CaseIterable, Hashable, Sendable {
        case h264
        case hevc
        case hevc10
        case hevc422
        case proRes422Proxy
        case proRes422LT
        case proRes422
        case proRes422HQ
        case proRes4444
        case proRes4444XQ
    }

    public enum Range: Hashable, Sendable {
        case preserve
        case sdr
        case displayP3
        case hdr10(peak: Float? = nil, average: Float? = nil)
        case hlg(peak: Float? = nil, average: Float? = nil)
    }

    public enum Sound: Hashable, Sendable {
        case aac(bitsPerSecond: Int? = nil)
        case lossless
    }

    @MemberwiseInit(.public) public struct Stereo: Hashable, Sendable {
        public var baseline: Double? = nil
        public var fieldOfView: Double? = nil
        public var disparity: Double? = nil
    }

    public var type: UTType? = nil
    public var codec: Codec = .hevc10
    public var range: Range = .preserve
    public var quality: Double = 0.92
    public var bitsPerSecond: Double? = nil
    public var longestSide: Int? = nil
    public var alpha: metal_pixel_alpha = .opaque
    public var highlights: HighlightMapping? = nil
    public var usesFullLevels: Bool = false
    public var stereo: Stereo? = nil
    public var sound: Sound = .aac()
}

extension ClipEncoding {
    fileprivate struct Light {
        let primaries: CVImageColorPrimaries
        let transfer: CVImageTransferFunction
        let matrix: CVImageYCbCrMatrix
        let headroom: Float
        var levels: (peak: Float, average: Float)? = nil
        var isMastered: Bool = false
    }

    struct Layout: Sendable {
        let width: Int
        let height: Int
        let longestSide: Int
        let space: CGColorSpace
        let alpha: metal_pixel_alpha
        let highlights: HighlightMapping?
        let isDithered: Bool
        let tags: CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>
        let buffers: CVPixelBufferCreationAttributes
    }

    fileprivate struct Traits {
        let type: AVVideoCodecType
        var withAlpha: AVVideoCodecType? = nil
        var bits = 10
        var format = kCVPixelFormatType_64RGBAHalf
        var full: OSType? = nil
        var profile: CFString? = nil
        var isSubsampled = true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR]

extension ClipEncoding.Range {
    fileprivate func light(in contract: PixelContract) -> ClipEncoding.Light {
        let headroom = contract.dynamicRange.effectiveHeadroom
        switch self {
        case .preserve: return (contract.dynamicRange.isExtended ? Self.hdr10() : contract.prefersDisplayP3 ? .displayP3 : .sdr).light(in: contract)
        case .sdr: return ClipEncoding.Light(primaries: .itu_R_709_2, transfer: .itu_R_709_2, matrix: .itu_R_709_2, headroom: 1)
        case .displayP3: return ClipEncoding.Light(primaries: .p3_D65, transfer: .itu_R_709_2, matrix: .itu_R_709_2, headroom: 1)
        case .hdr10(let stated, let average):
            let peak = stated ?? min(headroom * referenceWhite, 10_000)
            return ClipEncoding.Light(
                primaries: .itu_R_2020, transfer: .smpte_ST_2084_PQ, matrix: .itu_R_2020, headroom: stated.map { peak in peak / referenceWhite } ?? headroom, levels: (peak, average ?? 0), isMastered: true)
        case .hlg(let stated, let average):
            let peak = min(stated ?? headroom * referenceWhite, hlgPeak)
            return ClipEncoding.Light(primaries: .itu_R_2020, transfer: .itu_R_2100_HLG, matrix: .itu_R_2020, headroom: peak / referenceWhite, levels: (peak, average ?? 0))
        }
    }
}

extension ClipEncoding.Light {
    fileprivate var contentLevels: Data? { levels.map { levels in Data([levels.peak, levels.average].flatMap { level in UInt16(min(max(level, 0), Float(UInt16.max)).rounded()).bytes }) } }

    fileprivate var masteringDisplay: Data? {
        let displayP3: [UInt16] = [13_250, 34_500, 7_500, 3_000, 34_000, 16_000, 15_635, 16_450]
        return isMastered ? levels.map { levels in Data(displayP3.flatMap(\.bytes) + UInt32((min(max(levels.peak, 1), 10_000) * 10_000).rounded()).bytes + UInt32(1).bytes) } : nil
    }
}

extension FixedWidthInteger { fileprivate var bytes: [UInt8] { stride(from: bitWidth - UInt8.bitWidth, through: 0, by: -UInt8.bitWidth).map { place in UInt8(truncatingIfNeeded: self >> place) } } }

// --- [CODECS]

extension ClipEncoding.Codec {
    fileprivate var traits: ClipEncoding.Traits {
        switch self {
        case .h264:
            .init(type: .h264, bits: 8, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, profile: kVTProfileLevel_H264_High_AutoLevel)
        case .hevc:
            .init(
                type: .hevc, withAlpha: .hevcWithAlpha, bits: 8, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                profile: kVTProfileLevel_HEVC_Main_AutoLevel)
        case .hevc10:
            .init(type: .hevc, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, profile: kVTProfileLevel_HEVC_Main10_AutoLevel)
        case .hevc422: .init(type: .hevc, profile: kVTProfileLevel_HEVC_Main42210_AutoLevel)
        case .proRes422Proxy: .init(type: .proRes422Proxy)
        case .proRes422LT: .init(type: .proRes422LT)
        case .proRes422: .init(type: .proRes422)
        case .proRes422HQ: .init(type: .proRes422HQ)
        case .proRes4444: .init(type: .proRes4444, withAlpha: .proRes4444, bits: 12, isSubsampled: false)
        case .proRes4444XQ: .init(type: .appleProRes4444XQ, withAlpha: .appleProRes4444XQ, bits: 12, isSubsampled: false)
        }
    }
}

extension AVVideoCodecType { fileprivate var code: CMVideoCodecType { rawValue.utf8.reduce(0) { code, byte in code << UInt8.bitWidth | CMVideoCodecType(byte) } } }

// --- [REFUSALS]

private func refused(_ reason: RenderingError.Refusal.Reason, _ control: String, _ text: String) -> RenderingError { .refused(RenderingError.Refusal(reason, at: control, stating: text)) }

extension ClipEncoding {
    func container(of url: URL) throws(RenderingError) -> AVFileType {
        let type = type ?? UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie
        switch containers.first(where: { container in container.rawValue == type.identifier }) {
        case let container? where url.isFileURL: return container
        case .some, nil: throw refused(.unsupported, "type", "\(url.lastPathComponent): \(type.identifier) is no file a clip is written to. A .mov, .mp4 or .m4v is")
        }
    }

    func layout(width: Int, height: Int, in contract: PixelContract) throws(RenderingError) -> Layout {
        let traits = codec.traits
        let light = range.light(in: contract)
        let isOpaque = alpha == .opaque
        let holdsStereo = stereo == nil || isOpaque && traits.type == .hevc && traits.full != nil && VTIsStereoMVHEVCEncodeSupported()
        let refusals: [(isMet: Bool, refusal: RenderingError)] = [
            (isOpaque || traits.withAlpha != nil, refused(.unfit, "alpha", "\(codec) holds no transparency. hevc, proRes4444 and proRes4444XQ do")),
            (light.levels == nil || traits.bits > UInt8.bitWidth, refused(.unfit, "range", "\(codec) holds 8 bits, and a high dynamic range needs 10")),
            (!usesFullLevels || isOpaque && traits.full != nil, refused(.unfit, "usesFullLevels", "\(codec) holds video levels alone. h264, hevc and hevc10 hold full ones")),
            (holdsStereo, refused(.unfit, "stereo", "\(codec) holds no second eye here. An opaque hevc or hevc10 does, on a Mac that encodes MV-HEVC")),
            (light.levels.map { levels in levels.peak > 0 && levels.average >= 0 && levels.average <= levels.peak } ?? true, refused(.invalid, "range", "The light of a clip has a peak above 0 and an average up to it"))
        ]
        switch refusals.first(where: { isMet, _ in !isMet }) {
        case (_, let refusal)?: throw refusal
        case nil: ()
        }
        let fitted = try CGSize(width: width, height: height).fittedPixels(longestSide: longestSide ?? max(width, height))
        let size = traits.isSubsampled ? (width: max(2, fitted.width & ~1), height: max(2, fitted.height & ~1)) : fitted
        let colors: [CFString: String] = [
            kCVImageBufferColorPrimariesKey: light.primaries.rawValue, kCVImageBufferTransferFunctionKey: light.transfer.rawValue, kCVImageBufferYCbCrMatrixKey: light.matrix.rawValue
        ]
        let space =
            switch unsafe CVImageBufferCreateColorSpaceFromAttachments(colors as CFDictionary)?.takeRetainedValue() {
            case let space?: space
            case nil: throw RenderingError.unavailable(.colorSpace(light.transfer.rawValue))
            }
        var tags = CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>()
        (tags.colorPrimaries, tags.transferFunction, tags.yCbCrMatrix) = (light.primaries, light.transfer, light.matrix)
        (tags.contentLightLevelInfo, tags.masteringDisplayColorVolume) = (light.contentLevels, light.masteringDisplay)
        tags.alphaChannelMode = isOpaque ? nil : alpha == .straight ? .straightAlpha : .premultipliedAlpha
        let format = isOpaque ? usesFullLevels ? traits.full ?? traits.format : traits.format : traits.bits > UInt8.bitWidth ? traits.format : kCVPixelFormatType_32BGRA
        var buffers = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: format), size: CVImageSize(width: size.width, height: size.height), compatibility: .metalTexture)
        buffers.backing = .ioSurface
        let held = contract.dynamicRange.effectiveHeadroom
        return Layout(
            width: size.width, height: size.height, longestSide: max(fitted.width, fitted.height), space: space, alpha: alpha,
            highlights: highlights ?? (held > light.headroom ? .compress(sourceHeadroom: held, peakHeadroom: light.headroom) : nil), isDithered: traits.bits <= UInt8.bitWidth, tags: tags, buffers: buffers)
    }

    // --- [SETTINGS]

    func pictureSettings(of layout: Layout, over timeline: ImageTimeline, in contract: PixelContract) throws(RenderingError) -> [String: Any] {
        let traits = codec.traits
        let light = range.light(in: contract)
        let type = alpha == .opaque ? traits.type : traits.withAlpha ?? traits.type
        let supported = try supportedProperties(of: type, width: layout.width, height: layout.height)
        let share = min(max(quality, 0), 1)
        var stated: [CFString: Any] = [:]
        stated[kVTCompressionPropertyKey_AverageBitRate] = bitsPerSecond
        stated[kVTCompressionPropertyKey_Quality] = bitsPerSecond == nil && traits.profile != nil ? share : nil
        stated[kVTCompressionPropertyKey_ProfileLevel] = alpha == .opaque ? traits.profile : nil
        var hints: [CFString: Any] = [kVTCompressionPropertyKey_ExpectedFrameRate: 1 / timeline.interval.seconds, kVTCompressionPropertyKey_TargetQualityForAlpha: share]
        hints[kVTCompressionPropertyKey_ContentLightLevelInfo] = light.contentLevels
        hints[kVTCompressionPropertyKey_MasteringDisplayColorVolume] = light.masteringDisplay
        switch stated.keys.first(where: { property in !supported.contains(property as String) }) {
        case let property?: throw refused(.unsupported, "codec", "The encoder of \(codec) on this Mac takes no \(property)")
        case nil: ()
        }
        let properties = stated.merging(hints.filter { property, _ in supported.contains(property as String) }) { stated, _ in stated }.merging(stereo?.properties ?? [:]) { _, eyes in eyes }
        var settings: [String: Any] = [
            AVVideoCodecKey: type, AVVideoWidthKey: layout.width, AVVideoHeightKey: layout.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: light.primaries.rawValue, AVVideoTransferFunctionKey: light.transfer.rawValue, AVVideoYCbCrMatrixKey: light.matrix.rawValue
            ]
        ]
        settings[AVVideoCompressionPropertiesKey] = properties.isEmpty ? nil : Dictionary(uniqueKeysWithValues: properties.map { property, value in (property as String, value) })
        return settings
    }

    private func supportedProperties(of type: AVVideoCodecType, width: Int, height: Int) throws(RenderingError) -> Set<String> {
        var properties: CFDictionary?
        let status = unsafe VTCopySupportedPropertyDictionaryForEncoder(
            width: Int32(clamping: width), height: Int32(clamping: height), codecType: type.code, encoderSpecification: nil, encoderIDOut: nil, supportedPropertiesOut: &properties)
        switch (status, properties as? [String: Any]) {
        case (noErr, let properties?): return Set(properties.keys)
        default: throw refused(.unsupported, "codec", "No encoder on this Mac writes \(codec) at \(width) × \(height)")
        }
    }
}

extension ClipEncoding.Stereo {
    fileprivate var properties: [CFString: Any] {
        let eyes = ImageFrame.Eye.allCases.map(\.rawValue)
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs: eyes, kVTCompressionPropertyKey_MVHEVCViewIDs: eyes, kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs: eyes,
            kVTCompressionPropertyKey_HasLeftStereoEyeView: true, kVTCompressionPropertyKey_HasRightStereoEyeView: true
        ]
        properties[kVTCompressionPropertyKey_StereoCameraBaseline] = baseline.map { meters in (meters * 1_000_000).rounded() }
        properties[kVTCompressionPropertyKey_HorizontalFieldOfView] = fieldOfView.map { radians in (radians * 180_000 / .pi).rounded() }
        properties[kVTCompressionPropertyKey_HorizontalDisparityAdjustment] = disparity.map { share in (share * 10_000).rounded() }
        return properties
    }
}
