internal import AVFoundation
internal import Algorithms
internal import CoreGraphics
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Foundation
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import UniformTypeIdentifiers
internal import VideoToolbox

// --- [VALUES] --------------------------------------------------------------------------

let referenceWhite: Float = 203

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
    struct Format: Sendable {
        let file: AVFileType
        let encoding: ClipEncoding
        let size: CVImageSize
        let longestSide: Int
        let space: CGColorSpace
        let tags: CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>
    }

    struct Traits {
        let type: AVVideoCodecType
        var withAlpha: AVVideoCodecType? = nil
        var isDeep = true
        var format = kCVPixelFormatType_64RGBAHalf
        var full: OSType? = nil
        var profile: CFString? = nil
        var isSubsampled = true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGES]

extension ClipEncoding.Range {
    private var colors: (primaries: CVImageColorPrimaries, transfer: CVImageTransferFunction, matrix: CVImageYCbCrMatrix) {
        switch self {
        case .preserve, .sdr: (.itu_R_709_2, .itu_R_709_2, .itu_R_709_2)
        case .displayP3: (.p3_D65, .itu_R_709_2, .itu_R_709_2)
        case .hdr10: (.itu_R_2020, .smpte_ST_2084_PQ, .itu_R_2020)
        case .hlg: (.itu_R_2020, .itu_R_2100_HLG, .itu_R_2020)
        }
    }

    var light: (peak: Float?, average: Float?)? {
        switch self {
        case .preserve, .sdr, .displayP3: nil
        case .hdr10(let peak, let average), .hlg(let peak, let average): (peak, average)
        }
    }

    var isMeasured: Bool { light != nil && described().isEmpty }

    var headroom: Float {
        switch self {
        case .preserve, .sdr, .displayP3: 1
        case .hdr10(let peak, _): max(1, (peak ?? 10_000) / referenceWhite)
        case .hlg(let peak, _): max(1, min(peak ?? 1_000, 1_000) / referenceWhite)
        }
    }

    func described(by measured: SIMD2<Float>? = nil) -> [CMFormatDescription.Extensions.Key: Data] {
        switch (light?.peak ?? measured?.x, light?.average ?? measured?.y) {
        case (let peak?, let average?):
            let content = [peak, average].map { level in UInt16(min(max(level, 0), Float(UInt16.max)).rounded()) }
            let brightest = UInt32((min(max(peak, 1), 10_000) * 10_000).rounded())
            let displayP3: [UInt16] = [13_250, 34_500, 7_500, 3_000, 34_000, 16_000, 15_635, 16_450]
            let display = displayP3 + [UInt16(brightest >> 16), UInt16(truncatingIfNeeded: brightest), 0, 1]
            return colors.transfer == .smpte_ST_2084_PQ ? [.contentLightLevelInfo: content.bytes, .masteringDisplayColorVolume: display.bytes] : [.contentLightLevelInfo: content.bytes]
        default: return [:]
        }
    }

    // --- [TAGS]

    fileprivate var settings: [String: String] {
        [AVVideoColorPrimariesKey: colors.primaries.rawValue, AVVideoTransferFunctionKey: colors.transfer.rawValue, AVVideoYCbCrMatrixKey: colors.matrix.rawValue]
    }

    fileprivate func space() throws(RenderingError) -> CGColorSpace {
        let attachments: [CFString: String] = [
            kCVImageBufferColorPrimariesKey: colors.primaries.rawValue, kCVImageBufferTransferFunctionKey: colors.transfer.rawValue, kCVImageBufferYCbCrMatrixKey: colors.matrix.rawValue
        ]
        switch unsafe CVImageBufferCreateColorSpaceFromAttachments(attachments as CFDictionary)?.takeRetainedValue() {
        case let space?: return space
        case nil: throw .unavailable(.colorSpace(colors.transfer.rawValue))
        }
    }

    fileprivate func tags(alpha: metal_pixel_alpha) -> CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions> {
        var tags = CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>()
        let light = described()
        (tags.colorPrimaries, tags.transferFunction, tags.yCbCrMatrix) = (colors.primaries, colors.transfer, colors.matrix)
        (tags.contentLightLevelInfo, tags.masteringDisplayColorVolume) = (light[.contentLightLevelInfo], light[.masteringDisplayColorVolume])
        tags.alphaChannelMode = alpha == .opaque ? nil : alpha == .straight ? .straightAlpha : .premultipliedAlpha
        return tags
    }
}

extension [UInt16] { fileprivate var bytes: Data { Data(flatMap { number in [UInt8(truncatingIfNeeded: number >> 8), UInt8(truncatingIfNeeded: number)] }) } }

extension Sequence<UInt8> { fileprivate var number: UInt32 { reduce(0) { number, byte in (number << 8) + UInt32(byte) } } }

// --- [CODECS]

extension ClipEncoding.Codec {
    var traits: ClipEncoding.Traits {
        switch self {
        case .h264:
            .init(type: .h264, isDeep: false, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, profile: kVTProfileLevel_H264_High_AutoLevel)
        case .hevc:
            .init(
                type: .hevc, withAlpha: .hevcWithAlpha, isDeep: false, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                profile: kVTProfileLevel_HEVC_Main_AutoLevel)
        case .hevc10:
            .init(type: .hevc, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, profile: kVTProfileLevel_HEVC_Main10_AutoLevel)
        case .hevc422: .init(type: .hevc, profile: kVTProfileLevel_HEVC_Main42210_AutoLevel)
        case .proRes422Proxy: .init(type: .proRes422Proxy)
        case .proRes422LT: .init(type: .proRes422LT)
        case .proRes422: .init(type: .proRes422)
        case .proRes422HQ: .init(type: .proRes422HQ)
        case .proRes4444: .init(type: .proRes4444, withAlpha: .proRes4444, isSubsampled: false)
        case .proRes4444XQ: .init(type: .appleProRes4444XQ, withAlpha: .appleProRes4444XQ, isSubsampled: false)
        }
    }
}

extension ClipEncoding {
    var pixelFormat: OSType {
        let traits = codec.traits
        return alpha == .opaque ? usesFullLevels ? traits.full ?? traits.format : traits.format : traits.isDeep ? traits.format : kCVPixelFormatType_32BGRA
    }
}

// --- [WRITTEN_CLIPS]

extension CMFormatDescription {
    private func stated<Value>(_ key: Extensions.Key, as _: Value.Type = Value.self) -> Value? { extensions[key]?.propertyListRepresentation as? Value }

    var clipHeadroom: Float {
        let content = stated(.contentLightLevelInfo, as: Data.self).map { levels in Float(levels.prefix(2).number) }
        let display = stated(.masteringDisplayColorVolume, as: Data.self).map { volume in Float(volume.dropFirst(16).prefix(4).number) / 10_000 }
        let (peak, range) = ([content, display].compacted().first { level in level > 0 }, clipEncoding.range)
        return range == .hdr10() ? ClipEncoding.Range.hdr10(peak: peak ?? 1_000).headroom : range.headroom
    }

    var clipEncoding: ClipEncoding {
        let code = mediaSubType.rawValue
        let record = (stated(.sampleDescriptionExtensionAtoms, as: [String: Any].self)?["hvcC"] as? Data).map(Array.init) ?? []
        let bits: Int = record.count > 17 ? 8 + Int(record[17] & 7) : code == kCMVideoCodecType_H264 ? 8 : 10
        let depth: Int = stated(.bitsPerComponent) ?? bits
        let (isDeep, chroma) = (depth > UInt8.bitWidth, record.count > 16 ? record[16] & 3 : 1)
        let held = ClipEncoding.Codec.allCases.last { codec in
            let traits = codec.traits
            let codes = [traits.type, traits.withAlpha].compactMap { type in type?.rawValue.utf8.number }
            return traits.isDeep == isDeep && (codec != .hevc422 || chroma == 2) && codes.contains(code)
        }
        let codec = held ?? (isDeep ? .hevc10 : .hevc)
        let holdsAlpha: Bool = code == kCMVideoCodecType_HEVCWithAlpha || !codec.traits.isSubsampled && stated(.depth, as: Int.self) == 32
        let isClear: Bool = stated(.containsAlphaChannel) ?? holdsAlpha
        let isStraight = stated(.alphaChannelMode) == kCMFormatDescriptionAlphaChannelMode_StraightAlpha as String
        let transfer = stated(.transferFunction).flatMap(CVImageTransferFunction.init(rawValue:))
        let range: ClipEncoding.Range =
            switch (transfer, stated(.colorPrimaries).flatMap(CVImageColorPrimaries.init(rawValue:))) {
            case (.smpte_ST_2084_PQ?, _): .hdr10()
            case (.itu_R_2100_HLG?, _): .hlg()
            case (_, .p3_D65?), (_, .dci_P3?), (_, .itu_R_2020?): .displayP3
            default: .sdr
            }
        let spatial = AVSpatialVideoConfiguration(formatDescription: self)
        var eyes = ClipEncoding.Stereo()
        eyes.baseline = spatial.cameraSystemBaseline.map { micrometers in Double(micrometers) / 1_000_000 }
        eyes.fieldOfView = spatial.horizontalFieldOfView.map { degrees in Double(degrees) * Double.pi / 180_000 }
        eyes.disparity = spatial.disparityAdjustment.map { share in Double(share) / 10_000 }
        let isStereo = [Extensions.Key.hasLeftStereoEyeView, .hasRightStereoEyeView].allSatisfy { key in stated(key, as: Bool.self) == true }
        let isFull = stated(.fullRangeVideo, as: Bool.self) == true && codec.traits.full != nil
        return ClipEncoding(
            codec: isClear && codec.traits.withAlpha == nil ? .proRes4444 : codec, range: range, alpha: isClear ? isStraight ? .straight : .premultiplied : .opaque,
            usesFullLevels: !isClear && isFull, stereo: isStereo ? eyes : nil)
    }
}

// --- [FORMATS]

extension ClipEncoding {
    func format(of url: URL, width: Int, height: Int, in contract: PixelContract) throws(RenderingError) -> Format {
        let (traits, isOpaque, source) = (codec.traits, alpha == .opaque, contract.dynamicRange.effectiveHeadroom)
        let file = AVFileType(rawValue: (type ?? UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie).identifier)
        var encoding = self
        encoding.range = range == .preserve ? contract.dynamicRange.isExtended ? .hdr10() : contract.prefersDisplayP3 ? .displayP3 : .sdr : range
        let (light, headroom) = (encoding.range.light, encoding.range.headroom)
        encoding.highlights = highlights ?? (source > headroom ? .compress(sourceHeadroom: source, peakHeadroom: headroom) : nil)
        let (peak, average) = (light?.peak ?? .infinity, light?.average ?? 0)
        let holdsStereo = isOpaque && traits.type == .hevc && traits.full != nil && VTIsStereoMVHEVCEncodeSupported()
        try RenderingError.require(
            url.isFileURL && [.mov, .mp4, .m4v].contains(file), .unsupported, at: "type", stating: "\(url.lastPathComponent): \(file.rawValue) is no file a clip is written to. A .mov, .mp4 or .m4v is")
        try RenderingError.require(isOpaque || traits.withAlpha != nil, .unfit, at: "alpha", stating: "\(codec) holds no transparency. hevc, proRes4444 and proRes4444XQ do")
        try RenderingError.require(light == nil || traits.isDeep, .unfit, at: "range", stating: "\(codec) holds 8 bits, and a high dynamic range needs 10")
        try RenderingError.require(peak > 0 && average >= 0 && average <= peak, .invalid, at: "range", stating: "The light of a clip has a peak above 0 and an average up to it")
        try RenderingError.require(!usesFullLevels || isOpaque && traits.full != nil, .unfit, at: "usesFullLevels", stating: "\(codec) holds video levels alone. h264, hevc and hevc10 hold full ones")
        try RenderingError.require(stereo == nil || holdsStereo, .unfit, at: "stereo", stating: "\(codec) holds no second eye here. An opaque hevc or hevc10 does, on a Mac that encodes MV-HEVC")
        let fitted = try CGSize(width: width, height: height).fittedPixels(longestSide: longestSide ?? max(width, height))
        let size = traits.isSubsampled ? (width: max(2, fitted.width & ~1), height: max(2, fitted.height & ~1)) : fitted
        return Format(
            file: file, encoding: encoding, size: CVImageSize(width: size.width, height: size.height), longestSide: max(fitted.width, fitted.height), space: try encoding.range.space(), tags: encoding.range.tags(alpha: alpha))
    }
}

extension ClipEncoding.Format {
    var buffers: CVPixelBufferCreationAttributes {
        var buffers = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: encoding.pixelFormat), size: size, compatibility: .metalTexture)
        buffers.backing = .ioSurface
        return buffers
    }

    func settings(over timeline: ImageTimeline) throws(RenderingError) -> [String: Any] {
        let (codec, traits, isOpaque) = (encoding.codec, encoding.codec.traits, encoding.alpha == .opaque)
        let type = isOpaque ? traits.type : traits.withAlpha ?? traits.type
        var answered: CFDictionary?
        let status = unsafe VTCopySupportedPropertyDictionaryForEncoder(
            width: Int32(clamping: size.width), height: Int32(clamping: size.height), codecType: type.rawValue.utf8.number, encoderSpecification: nil, encoderIDOut: nil, supportedPropertiesOut: &answered)
        let supported = Set((answered as? [String: Any] ?? [:]).keys)
        try RenderingError.require(status == noErr && !supported.isEmpty, .unsupported, at: "codec", stating: "No encoder on this Mac writes \(codec) at \(size.width) × \(size.height)")
        let (share, light) = (min(max(encoding.quality, 0), 1), encoding.range.described())
        var properties: [CFString: Any] = [kVTCompressionPropertyKey_ExpectedFrameRate: timeline.framesPerSecond, kVTCompressionPropertyKey_TargetQualityForAlpha: share]
        properties[kVTCompressionPropertyKey_ContentLightLevelInfo] = light[.contentLightLevelInfo]
        properties[kVTCompressionPropertyKey_MasteringDisplayColorVolume] = light[.masteringDisplayColorVolume]
        properties = properties.filter { property, _ in supported.contains(property as String) }
        properties[kVTCompressionPropertyKey_AverageBitRate] = encoding.bitsPerSecond
        properties[kVTCompressionPropertyKey_Quality] = encoding.bitsPerSecond == nil && traits.profile != nil ? share : nil
        properties[kVTCompressionPropertyKey_ProfileLevel] = isOpaque ? traits.profile : nil
        let refused = properties.keys.map { property in property as String }.first { property in !supported.contains(property) }
        try RenderingError.require(refused == nil, .unsupported, at: "codec", stating: "The encoder of \(codec) on this Mac takes no \(refused ?? "property")")
        properties.merge(encoding.stereo?.properties ?? [:]) { _, eyes in eyes }
        var settings: [String: Any] = [AVVideoCodecKey: type, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoColorPropertiesKey: encoding.range.settings]
        settings[AVVideoCompressionPropertiesKey] = properties.isEmpty ? nil : properties
        return settings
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
