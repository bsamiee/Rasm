internal import AVFoundation
internal import CoreGraphics
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import UniformTypeIdentifiers
internal import VideoToolbox

// --- [VALUES] --------------------------------------------------------------------------

let referenceWhite: Float = 203

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ClipEncoding: Sendable {
    public enum Codec: String, CaseIterable, CustomStringConvertible, Sendable {
        case h264, hevc, hevc10, hevc422
        case proRes422Proxy, proRes422LT, proRes422, proRes422HQ, proRes4444, proRes4444XQ

        public var description: String { rawValue }
        var isDeep: Bool { self != .h264 && self != .hevc }
        fileprivate var isSubsampled: Bool { self != .proRes4444 && self != .proRes4444XQ }
        fileprivate var withAlpha: AVVideoCodecType? { self == .hevc ? .hevcWithAlpha : isSubsampled ? nil : type }
        fileprivate var holdsFullLevels: Bool { !isDeep || self == .hevc10 }

        fileprivate var type: AVVideoCodecType {
            switch self {
            case .h264: .h264
            case .hevc, .hevc10, .hevc422: .hevc
            case .proRes422Proxy: .proRes422Proxy
            case .proRes422LT: .proRes422LT
            case .proRes422: .proRes422
            case .proRes422HQ: .proRes422HQ
            case .proRes4444: .proRes4444
            case .proRes4444XQ: .appleProRes4444XQ
            }
        }

        fileprivate var profile: CFString? {
            switch self {
            case .h264: kVTProfileLevel_H264_High_AutoLevel
            case .hevc: kVTProfileLevel_HEVC_Main_AutoLevel
            case .hevc10: kVTProfileLevel_HEVC_Main10_AutoLevel
            case .hevc422: kVTProfileLevel_HEVC_Main42210_AutoLevel
            default: nil
            }
        }
    }

    public struct Range: Hashable, Sendable {
        let primaries: CVImageColorPrimaries
        let transfer: CVImageTransferFunction
        let matrix: CVImageYCbCrMatrix
        var ceiling: Float? = nil
        var peak: Float? = nil
        var average: Float? = nil
        var display: Data? = nil

        public static let sdr = Self(primaries: .itu_R_709_2, transfer: .itu_R_709_2, matrix: .itu_R_709_2)
        public static let displayP3 = Self(primaries: .p3_D65, transfer: .itu_R_709_2, matrix: .itu_R_709_2)

        public static func hdr10(peak: Float? = nil, average: Float? = nil, masteringDisplayColorVolume display: Data? = nil) -> Self {
            Self(primaries: .itu_R_2020, transfer: .smpte_ST_2084_PQ, matrix: .itu_R_2020, ceiling: 10_000, peak: peak, average: average, display: display)
        }

        public static func hlg(peak: Float? = nil, average: Float? = nil, masteringDisplayColorVolume display: Data? = nil) -> Self {
            Self(primaries: .itu_R_2020, transfer: .itu_R_2100_HLG, matrix: .itu_R_2020, ceiling: 1_000, peak: peak, average: average, display: display)
        }
    }

    public enum Sound: Hashable, Sendable {
        case aac(bitsPerSecond: Int? = nil)
        case lossless
    }

    @MemberwiseInit(.public) public struct Stereo: Hashable, Sendable {
        public var baseline: Double? = nil
        public var fieldOfView: Double? = nil
        public var disparity: Double? = nil
        public var primary: ImageFrame.Eye? = nil
    }

    public var type: UTType? = nil
    public var codec: Codec = .hevc10
    public var range: Range? = nil
    public var quality: Double = 0.92
    public var bitsPerSecond: Double? = nil
    public var longestSide: Int? = nil
    public var alpha: shading_color_alpha = .opaque
    public var highlights: HighlightMapping? = nil
    public var usesFullLevels: Bool = false
    public var stereo: Stereo? = nil
    public var sound: Sound = .aac()
}

extension ClipEncoding {
    struct Format: Sendable {
        let file: AVFileType
        let encoding: ClipEncoding
        let range: Range
        let size: CVImageSize
        let tags: CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>
    }
}

extension ClipEncoding {
    var eyes: [ImageFrame.Eye?] { stereo == nil ? [nil] : ImageFrame.Eye.allCases }
    var pixelFormat: OSType {
        switch (codec, alpha) {
        case (.h264, .opaque), (.hevc, .opaque): usesFullLevels ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (.h264, _), (.hevc, _): kCVPixelFormatType_32BGRA
        case (.hevc10, _): usesFullLevels ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        default: kCVPixelFormatType_64RGBAHalf
        }
    }

    func decodedBytes(at size: CMVideoDimensions) -> Int {
        let (width, height) = (Int128(size.width), Int128(size.height))
        let pixels = width * height
        let bytes: Int128 =
            switch pixelFormat {
            case kCVPixelFormatType_64RGBAHalf: pixels * Int128(BitmapLayout.rgba16Float.bytesPerPixel)
            case kCVPixelFormatType_32BGRA: pixels * Int128(BitmapLayout.rgba8.bytesPerPixel)
            default: (pixels + 2 * ((width + 1) / 2) * ((height + 1) / 2)) * (codec.isDeep ? 2 : 1)
            }
        return Int(clamping: bytes * Int128(eyes.count))
    }
}

extension ClipEncoding {
    func format(of url: URL, width: Int, height: Int, in contract: PixelContract) throws(RenderingError) -> Format {
        let (isOpaque, source) = (alpha == .opaque, contract.dynamicRange.effectiveHeadroom)
        let file = (type ?? UTType(filenameExtension: url.pathExtension)).map { type in AVFileType(rawValue: type.identifier) }
        let range = range ?? (contract.dynamicRange.isExtended ? .hdr10() : contract.prefersDisplayP3 ? .displayP3 : .sdr)
        let holdsStereo = isOpaque && codec.type == .hevc && codec.holdsFullLevels && VTIsStereoMVHEVCEncodeSupported()
        let listed: AVFileType? = url.isFileURL ? file.flatMap { type in [AVFileType.mov, .mp4, .m4v].contains(type) ? type : nil } : nil
        let refusal = "\(url.lastPathComponent): \(file?.rawValue ?? "this") is no file a clip is written to. A .mov, .mp4 or .m4v is"
        let written = try RenderingError.require(listed, or: .refused(.init(.unsupported, at: "type", stating: refusal)))
        try RenderingError.require(isOpaque || codec.withAlpha != nil, .unfit, at: "alpha", stating: "\(codec) holds no transparency. hevc, proRes4444 and proRes4444XQ do")
        try RenderingError.require(range.ceiling == nil || codec.isDeep, .unfit, at: "range", stating: "\(codec) holds 8 bits, and a high dynamic range needs 10")
        try range.requireStated()
        try RenderingError.require(
            !usesFullLevels || isOpaque && codec.holdsFullLevels, .unfit, at: "usesFullLevels", stating: "\(codec) holds video levels alone. h264, hevc and hevc10 hold full ones")
        try RenderingError.require(stereo == nil || holdsStereo, .unfit, at: "stereo", stating: "\(codec) holds no second eye here. An opaque hevc or hevc10 does, on a Mac that encodes MV-HEVC")
        var encoding = self
        encoding.highlights = highlights ?? (source > range.headroom ? .compress(sourceHeadroom: source, peakHeadroom: range.headroom) : nil)
        let fitted = try CGSize(width: width, height: height).fittedPixels(longestSide: longestSide ?? max(width, height))
        let size = codec.isSubsampled ? (width: max(2, fitted.width & ~1), height: max(2, fitted.height & ~1)) : fitted
        var tags = CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>()
        (tags.colorPrimaries, tags.transferFunction, tags.yCbCrMatrix) = (range.primaries, range.transfer, range.matrix)
        (tags.contentLightLevelInfo, tags.masteringDisplayColorVolume) = (try range.content(), range.display)
        tags.alphaChannelMode = isOpaque ? nil : alpha == .straight ? .straightAlpha : .premultipliedAlpha
        return Format(file: written, encoding: encoding, range: range, size: CVImageSize(width: size.width, height: size.height), tags: tags)
    }
}

extension ClipEncoding.Range {
    static let widest = [hdr10(), hlg(), displayP3, sdr]

    var isMeasured: Bool { ceiling != nil && (peak == nil || average == nil) }
    var headroom: Float { ceiling.map { ceiling in max(1, min(peak ?? ceiling, ceiling) / referenceWhite) } ?? 1 }

    func isAlike(_ other: Self) -> Bool { transfer == other.transfer && primaries == other.primaries }

    func content(by measured: SIMD2<Float>? = nil) throws(RenderingError) -> Data? {
        switch (peak ?? measured?.x, average ?? measured?.y) {
        case (let peak?, let average?):
            let levels = [peak, min(average, peak)].compactMap { level in UInt16(exactly: level.rounded()) }
            try RenderingError.require(levels.count == 2, .invalid, at: "range", stating: "The light of a clip is written in whole nits up to \(UInt16.max)")
            return levels.map(\.bigEndian).withUnsafeBytes { bytes in unsafe Data(bytes) }
        default: return nil
        }
    }

    fileprivate func requireStated() throws(RenderingError) {
        let (peak, average) = (peak ?? .greatestFiniteMagnitude, average ?? 0)
        try RenderingError.require(peak.isFinite && peak > 0 && average >= 0 && average <= peak, .invalid, at: "range", stating: "The light of a clip has a peak above 0 and an average up to it")
        try RenderingError.require(display.map { display in display.count == 24 } ?? true, .malformed, at: "range", stating: "The volume of a mastering display takes 24 bytes")
    }
}

extension ClipEncoding.Format {
    private var type: AVVideoCodecType { encoding.alpha == .opaque ? encoding.codec.type : encoding.codec.withAlpha ?? encoding.codec.type }

    func settings(over timeline: ImageTimeline) throws(RenderingError) -> [String: Any] {
        let place = "\(encoding.codec) at \(size.width) × \(size.height)"
        let (width, height) = (Int32(exactly: size.width), Int32(exactly: size.height))
        try RenderingError.require(width != nil && height != nil, .unsupported, at: "codec", stating: "No encoder on this Mac writes \(place)")
        var answered: CFDictionary?
        let status = unsafe VTCopySupportedPropertyDictionaryForEncoder(
            width: width ?? 0, height: height ?? 0, codecType: type.code, encoderSpecification: nil, encoderIDOut: nil, supportedPropertiesOut: &answered)
        try RenderingError.require(status == noErr, .unsupported, at: "codec", stating: "No encoder on this Mac writes \(place). VideoToolbox answers \(status)")
        let supported = try RenderingError.require(answered as? [String: [String: Any]], or: .refused(.init(.unsupported, at: "codec", stating: "The encoder of \(place) states no properties")))
        return try settings(over: timeline, by: supported)
    }

    func settings(over timeline: ImageTimeline, by supported: [String: [String: Any]]) throws(RenderingError) -> [String: Any] {
        let (codec, alpha) = (encoding.codec, encoding.alpha)
        try RenderingError.require(encoding.quality.isFinite, .invalid, at: "quality", stating: "The quality of a clip is a share from 0 to 1")
        let share = Float(min(max(encoding.quality, 0), 1)) as NSNumber
        let rate = try encoding.bitsPerSecond.map { bits throws(RenderingError) in
            try RenderingError.require(
                Int32(exactly: bits).flatMap { bits in bits > 0 ? bits as NSNumber : nil },
                or: .refused(.init(.invalid, at: "bitsPerSecond", value: bits, stating: "A clip takes a whole number of bits a second above 0")))
        }
        var hints: [CFString: AnyObject] = [kVTCompressionPropertyKey_ExpectedFrameRate: timeline.framesPerSecond as NSNumber]
        hints[kVTCompressionPropertyKey_TargetQualityForAlpha] = type == .hevcWithAlpha ? share : nil
        hints[kVTCompressionPropertyKey_AlphaChannelMode] = alpha == .opaque ? nil : (alpha == .straight ? kVTAlphaChannelMode_StraightAlpha : kVTAlphaChannelMode_PremultipliedAlpha) as NSString
        hints[kVTCompressionPropertyKey_ContentLightLevelInfo] = tags.contentLightLevelInfo.map { content in content as CFData }
        hints[kVTCompressionPropertyKey_MasteringDisplayColorVolume] = tags.masteringDisplayColorVolume.map { display in display as CFData }
        var needs: [CFString: AnyObject] = try encoding.stereo?.properties ?? [:]
        needs[kVTCompressionPropertyKey_AverageBitRate] = rate
        needs[kVTCompressionPropertyKey_Quality] = rate == nil && codec.profile != nil ? share : nil
        needs[kVTCompressionPropertyKey_ProfileLevel] = alpha == .opaque ? codec.profile : nil
        func isTaken(_ property: CFString, _ value: AnyObject) -> Bool {
            let entry = supported[property as String]
            let isWritable = entry?[kVTPropertyReadWriteStatusKey as String] as? String != kVTPropertyReadWriteStatus_ReadOnly as String
            let isListed = (entry?[kVTPropertySupportedValueListKey as String] as? [NSObject])?.contains { listed in listed.isEqual(value) } ?? true
            let bounds = [kVTPropertySupportedValueMinimumKey, kVTPropertySupportedValueMaximumKey].map { key in (entry?[key as String] as? NSNumber)?.doubleValue }
            let isBounded = (value as? NSNumber).map { value in (bounds[0] ?? -.infinity) <= value.doubleValue && value.doubleValue <= (bounds[1] ?? .infinity) } ?? true
            return entry != nil && isWritable && isListed && isBounded
        }
        let refused = needs.sorted { one, other in (one.key as String) < (other.key as String) }.first { property, value in !isTaken(property, value) }
        try RenderingError.require(
            refused == nil, .unsupported, at: "codec",
            stating: "The encoder of \(codec) on this Mac takes no \(refused.map { property, value in "\(property) of \(value)" } ?? "property") at \(size.width) × \(size.height)")
        let properties = hints.filter { property, value in isTaken(property, value) }.merging(needs) { _, needed in needed }
        var settings: [String: Any] = [AVVideoCodecKey: type, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoAllowWideColorKey: true]
        settings[AVVideoCompressionPropertiesKey] = properties.isEmpty ? nil : properties
        return settings
    }
}

extension ClipEncoding.Stereo {
    private static let scales = (baseline: 1_000_000.0, fieldOfView: 180_000.0 / .pi, disparity: 10_000.0)

    fileprivate init(_ spatial: AVSpatialVideoConfiguration, primary: ImageFrame.Eye?) {
        self.init(
            baseline: spatial.cameraSystemBaseline.map { micrometers in Double(micrometers) / Self.scales.baseline },
            fieldOfView: spatial.horizontalFieldOfView.map { degrees in Double(degrees) / Self.scales.fieldOfView },
            disparity: spatial.disparityAdjustment.map { share in Double(share) / Self.scales.disparity }, primary: primary)
    }

    fileprivate var properties: [CFString: AnyObject] {
        get throws(RenderingError) {
            func stated(_ value: Double?, times scale: Double, at place: String, in range: ClosedRange<Double>) throws(RenderingError) -> NSNumber? {
                try value.map { value throws(RenderingError) in
                    let scaled = (value * scale).rounded()
                    try RenderingError.require(
                        range.contains(scaled), .outside((range.lowerBound / scale)...(range.upperBound / scale)), at: "stereo.\(place)", stating: "\(value) is no \(place) a stereo clip states")
                    return NSNumber(value: scaled)
                }
            }
            let eyes = ImageFrame.Eye.allCases.map(\.rawValue) as NSArray
            var properties: [CFString: AnyObject] = [
                kVTCompressionPropertyKey_MVHEVCVideoLayerIDs: eyes, kVTCompressionPropertyKey_MVHEVCViewIDs: eyes, kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs: eyes,
                kVTCompressionPropertyKey_HasLeftStereoEyeView: true as NSNumber, kVTCompressionPropertyKey_HasRightStereoEyeView: true as NSNumber
            ]
            let most = Double(UInt32.max)
            properties[kVTCompressionPropertyKey_StereoCameraBaseline] = try stated(baseline, times: Self.scales.baseline, at: "baseline", in: 0...most)
            properties[kVTCompressionPropertyKey_HorizontalFieldOfView] = try stated(fieldOfView, times: Self.scales.fieldOfView, at: "fieldOfView", in: 0...most)
            properties[kVTCompressionPropertyKey_HorizontalDisparityAdjustment] = try stated(disparity, times: Self.scales.disparity, at: "disparity", in: -10_000...10_000)
            properties[kVTCompressionPropertyKey_HeroEye] = primary.map { eye in (eye == .left ? kVTHeroEye_Left : kVTHeroEye_Right) as NSString }
            return properties
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CMFormatDescription {
    func clipFormat(hasLayers: Bool) -> (encoding: ClipEncoding, headroom: Float) {
        let code = mediaSubType.rawValue
        let isHEVC = code == kCMVideoCodecType_HEVC || code == kCMVideoCodecType_HEVCWithAlpha
        let record = isHEVC ? stated(.sampleDescriptionExtensionAtoms, as: [String: Any].self)?["hvcC"] as? Data ?? Data() : Data()
        let bits = record.bytes.loadUnaligned(fromByteOffset: 17, as: UInt8.self).map { byte in UInt8.bitWidth + Int(byte & 7) }
        let depth: Int = stated(.bitsPerComponent) ?? bits ?? (code == kCMVideoCodecType_H264 ? 8 : 10)
        let (isDeep, chroma) = (depth > UInt8.bitWidth, (record.bytes.loadUnaligned(fromByteOffset: 16, as: UInt8.self) ?? 1) & 3)
        let held = ClipEncoding.Codec.allCases.last { codec in codec.isDeep == isDeep && (codec != .hevc422 || chroma == 2) && (codec.type.code == code || codec.withAlpha?.code == code) }
        let codec = held ?? (isDeep ? .hevc10 : .hevc)
        let holdsAlpha: Bool = code == kCMVideoCodecType_HEVCWithAlpha || !codec.isSubsampled && stated(.depth, as: Int.self) == 32
        let isClear: Bool = stated(.containsAlphaChannel) ?? holdsAlpha
        let isStraight = stated(.alphaChannelMode) == kCMFormatDescriptionAlphaChannelMode_StraightAlpha as String
        let transfer = stated(.transferFunction).flatMap(CVImageTransferFunction.init(rawValue:))
        let light = light
        let range: ClipEncoding.Range =
            switch (transfer, stated(.colorPrimaries).flatMap(CVImageColorPrimaries.init(rawValue:))) {
            case (.smpte_ST_2084_PQ?, _): .hdr10(peak: light.peak, average: light.average, masteringDisplayColorVolume: light.display)
            case (.itu_R_2100_HLG?, _): .hlg(peak: light.peak, average: light.average, masteringDisplayColorVolume: light.display)
            case (_, .p3_D65?), (_, .dci_P3?), (_, .itu_R_2020?): .displayP3
            default: .sdr
            }
        let side: String? = stated(.heroEye)
        let hero: ImageFrame.Eye? = side == kCMFormatDescriptionHeroEye_Left as String ? .left : side == kCMFormatDescriptionHeroEye_Right as String ? .right : nil
        let isStereo = hasLayers || [Extensions.Key.hasLeftStereoEyeView, .hasRightStereoEyeView].allSatisfy { key in stated(key, as: Bool.self) == true }
        let isFull = stated(.fullRangeVideo, as: Bool.self) == true && codec.holdsFullLevels
        let encoding = ClipEncoding(
            codec: isClear && codec.withAlpha == nil ? .proRes4444 : codec, range: range, alpha: isClear ? isStraight ? .straight : .premultiplied : .opaque, usesFullLevels: !isClear && isFull,
            stereo: isStereo ? ClipEncoding.Stereo(AVSpatialVideoConfiguration(formatDescription: self), primary: hero) : nil)
        let brightest = light.display.map { volume in Float(volume.bytes.load(fromByteOffset: 16, as: UInt32.self, .bigEndian)) / 10_000 }
        let fallback = brightest.flatMap { peak in peak > 0 ? peak : nil } ?? 1_000
        return (encoding, transfer == .smpte_ST_2084_PQ && light.peak == nil ? ClipEncoding.Range.hdr10(peak: fallback).headroom : range.headroom)
    }

    private var light: (peak: Float?, average: Float?, display: Data?) {
        let content: Data = stated(.contentLightLevelInfo) ?? Data()
        let volume: Data? = stated(.masteringDisplayColorVolume)
        func level(at offset: Int) -> Float? {
            let nits = content.bytes.load(fromByteOffset: offset, as: UInt16.self, .bigEndian)
            return nits > 0 ? Float(nits) : nil
        }
        return (content.count >= 2 ? level(at: 0) : nil, content.count == 4 ? level(at: 2) : nil, volume?.count == 24 ? volume : nil)
    }

    private func stated<Value>(_ key: Extensions.Key, as _: Value.Type = Value.self) -> Value? { extensions[key]?.propertyListRepresentation as? Value }
}

extension AVVideoCodecType { fileprivate var code: FourCharCode { CMFormatDescription.MediaSubType(string: rawValue).rawValue } }
