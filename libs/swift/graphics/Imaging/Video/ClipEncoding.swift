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
private let masteringScale: Float = 10_000

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ClipEncoding: Sendable {
    public struct Codec: CaseIterable, CustomStringConvertible, Hashable, Sendable {
        public let description: String
        let type: AVVideoCodecType
        var withAlpha: AVVideoCodecType? = nil
        var isDeep = true
        var format = kCVPixelFormatType_64RGBAHalf
        var full: OSType? = nil
        var profile: String? = nil
        var isSubsampled = true

        public static let h264 = Self(
            description: "h264", type: .h264, isDeep: false, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            profile: kVTProfileLevel_H264_High_AutoLevel as String)
        public static let hevc = Self(
            description: "hevc", type: .hevc, withAlpha: .hevcWithAlpha, isDeep: false, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            profile: kVTProfileLevel_HEVC_Main_AutoLevel as String)
        public static let hevc10 = Self(
            description: "hevc10", type: .hevc, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, full: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            profile: kVTProfileLevel_HEVC_Main10_AutoLevel as String)
        public static let hevc422 = Self(description: "hevc422", type: .hevc, profile: kVTProfileLevel_HEVC_Main42210_AutoLevel as String)
        public static let proRes422Proxy = Self(description: "proRes422Proxy", type: .proRes422Proxy)
        public static let proRes422LT = Self(description: "proRes422LT", type: .proRes422LT)
        public static let proRes422 = Self(description: "proRes422", type: .proRes422)
        public static let proRes422HQ = Self(description: "proRes422HQ", type: .proRes422HQ)
        public static let proRes4444 = Self(description: "proRes4444", type: .proRes4444, withAlpha: .proRes4444, isSubsampled: false)
        public static let proRes4444XQ = Self(description: "proRes4444XQ", type: .appleProRes4444XQ, withAlpha: .appleProRes4444XQ, isSubsampled: false)
        public static let allCases = [h264, hevc, hevc10, hevc422, proRes422Proxy, proRes422LT, proRes422, proRes422HQ, proRes4444, proRes4444XQ]
    }

    public struct Range: Hashable, Sendable {
        let primaries: CVImageColorPrimaries
        let transfer: CVImageTransferFunction
        let matrix: CVImageYCbCrMatrix
        var ceiling: Float? = nil
        var peak: Float? = nil
        var average: Float? = nil

        public static let sdr = Self(primaries: .itu_R_709_2, transfer: .itu_R_709_2, matrix: .itu_R_709_2)
        public static let displayP3 = Self(primaries: .p3_D65, transfer: .itu_R_709_2, matrix: .itu_R_709_2)

        public static func hdr10(peak: Float? = nil, average: Float? = nil) -> Self {
            Self(primaries: .itu_R_2020, transfer: .smpte_ST_2084_PQ, matrix: .itu_R_2020, ceiling: 10_000, peak: peak, average: average)
        }

        public static func hlg(peak: Float? = nil, average: Float? = nil) -> Self {
            Self(primaries: .itu_R_2020, transfer: .itu_R_2100_HLG, matrix: .itu_R_2020, ceiling: 1_000, peak: peak, average: average)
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
        let longestSide: Int
        let tags: CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>
    }
}

extension ClipEncoding.Range {
    var isMeasured: Bool { ceiling != nil && described() == nil }

    var headroom: Float { ceiling.map { ceiling in max(1, min(peak ?? ceiling, ceiling) / referenceWhite) } ?? 1 }

    func described(by measured: SIMD2<Float>? = nil) -> (content: Data, display: Data?)? {
        switch (peak ?? measured?.x, average ?? measured?.y) {
        case (let peak?, let average?):
            let content = [peak, average].map { level in UInt16(min(max(level, 0), Float(UInt16.max)).rounded()) }
            let brightest = UInt32((min(max(peak, 1), masteringScale) * masteringScale).rounded())
            let displayP3: [UInt16] = [13_250, 34_500, 7_500, 3_000, 34_000, 16_000, 15_635, 16_450]
            let display = displayP3 + [UInt16(brightest >> 16), UInt16(truncatingIfNeeded: brightest), 0, 1]
            return (content.bytes, transfer == .smpte_ST_2084_PQ ? display.bytes : nil)
        default: return nil
        }
    }
}

extension ClipEncoding {
    var pixelFormat: OSType { alpha == .opaque ? usesFullLevels ? codec.full ?? codec.format : codec.format : codec.isDeep ? codec.format : kCVPixelFormatType_32BGRA }

    func decodedBytes(at size: CMVideoDimensions) -> Int {
        let (width, height) = (Int128(size.width), Int128(size.height))
        let pixels = width * height
        let bytes: Int128 =
            switch pixelFormat {
            case kCVPixelFormatType_64RGBAHalf: pixels * Int128(BitmapLayout.rgba16Float.bytesPerPixel)
            case kCVPixelFormatType_32BGRA: pixels * Int128(BitmapLayout.rgba8.bytesPerPixel)
            default: (pixels + 2 * ((width + 1) / 2) * ((height + 1) / 2)) * (codec.isDeep ? 2 : 1)
            }
        return Int(clamping: bytes * Int128(stereo == nil ? 1 : ImageFrame.Eye.allCases.count))
    }
}

// --- [FORMATS]

extension ClipEncoding {
    func format(of url: URL, width: Int, height: Int, in contract: PixelContract) throws(RenderingError) -> Format {
        let (isOpaque, source) = (alpha == .opaque, contract.dynamicRange.effectiveHeadroom)
        let file = AVFileType(rawValue: (type ?? UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie).identifier)
        let range = range ?? (contract.dynamicRange.isExtended ? .hdr10() : contract.prefersDisplayP3 ? .displayP3 : .sdr)
        let (peak, average) = (range.peak ?? .infinity, range.average ?? 0)
        let holdsStereo = isOpaque && codec.type == .hevc && codec.full != nil && VTIsStereoMVHEVCEncodeSupported()
        try RenderingError.require(
            url.isFileURL && [.mov, .mp4, .m4v].contains(file), .unsupported, at: "type", stating: "\(url.lastPathComponent): \(file.rawValue) is no file a clip is written to. A .mov, .mp4 or .m4v is"
        )
        try RenderingError.require(isOpaque || codec.withAlpha != nil, .unfit, at: "alpha", stating: "\(codec) holds no transparency. hevc, proRes4444 and proRes4444XQ do")
        try RenderingError.require(range.ceiling == nil || codec.isDeep, .unfit, at: "range", stating: "\(codec) holds 8 bits, and a high dynamic range needs 10")
        try RenderingError.require(peak > 0 && average >= 0 && average <= peak, .invalid, at: "range", stating: "The light of a clip has a peak above 0 and an average up to it")
        try RenderingError.require(!usesFullLevels || isOpaque && codec.full != nil, .unfit, at: "usesFullLevels", stating: "\(codec) holds video levels alone. h264, hevc and hevc10 hold full ones")
        try RenderingError.require(stereo == nil || holdsStereo, .unfit, at: "stereo", stating: "\(codec) holds no second eye here. An opaque hevc or hevc10 does, on a Mac that encodes MV-HEVC")
        var encoding = self
        encoding.highlights = highlights ?? (source > range.headroom ? .compress(sourceHeadroom: source, peakHeadroom: range.headroom) : nil)
        let fitted = try CGSize(width: width, height: height).fittedPixels(longestSide: longestSide ?? max(width, height))
        let size = codec.isSubsampled ? (width: max(2, fitted.width & ~1), height: max(2, fitted.height & ~1)) : fitted
        var tags = CVAttachmentContainer<CVPixelBufferAttachmentKeyDefinitions>()
        let light = range.described()
        (tags.colorPrimaries, tags.transferFunction, tags.yCbCrMatrix) = (range.primaries, range.transfer, range.matrix)
        (tags.contentLightLevelInfo, tags.masteringDisplayColorVolume) = (light?.content, light?.display)
        tags.alphaChannelMode = isOpaque ? nil : alpha == .straight ? .straightAlpha : .premultipliedAlpha
        return Format(file: file, encoding: encoding, range: range, size: CVImageSize(width: size.width, height: size.height), longestSide: max(fitted.width, fitted.height), tags: tags)
    }
}

extension ClipEncoding.Format {
    func settings(over timeline: ImageTimeline) throws(RenderingError) -> [String: Any] {
        let (codec, isOpaque) = (encoding.codec, encoding.alpha == .opaque)
        let type = isOpaque ? codec.type : codec.withAlpha ?? codec.type
        var answered: CFDictionary?
        let status = unsafe VTCopySupportedPropertyDictionaryForEncoder(
            width: Int32(clamping: size.width), height: Int32(clamping: size.height), codecType: type.rawValue.utf8.number, encoderSpecification: nil, encoderIDOut: nil,
            supportedPropertiesOut: &answered)
        let supported = Set((answered as? [String: Any] ?? [:]).keys)
        try RenderingError.require(status == noErr && !supported.isEmpty, .unsupported, at: "codec", stating: "No encoder on this Mac writes \(codec) at \(size.width) × \(size.height)")
        let (share, light) = (min(max(encoding.quality, 0), 1), range.described())
        var properties: [CFString: Any] = [kVTCompressionPropertyKey_ExpectedFrameRate: timeline.framesPerSecond, kVTCompressionPropertyKey_TargetQualityForAlpha: share]
        properties[kVTCompressionPropertyKey_ContentLightLevelInfo] = light?.content
        properties[kVTCompressionPropertyKey_MasteringDisplayColorVolume] = light?.display
        properties = properties.filter { property, _ in supported.contains(property as String) }
        properties[kVTCompressionPropertyKey_AverageBitRate] = encoding.bitsPerSecond
        properties[kVTCompressionPropertyKey_Quality] = encoding.bitsPerSecond == nil && codec.profile != nil ? share : nil
        properties[kVTCompressionPropertyKey_ProfileLevel] = isOpaque ? codec.profile : nil
        let refused = properties.keys.map { property in property as String }.first { property in !supported.contains(property) }
        try RenderingError.require(refused == nil, .unsupported, at: "codec", stating: "The encoder of \(codec) on this Mac takes no \(refused ?? "property")")
        properties.merge(encoding.stereo?.properties ?? [:]) { _, eyes in eyes }
        var settings: [String: Any] = [AVVideoCodecKey: type, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height, AVVideoAllowWideColorKey: true]
        settings[AVVideoCompressionPropertiesKey] = properties.isEmpty ? nil : properties
        return settings
    }
}

extension ClipEncoding.Stereo {
    private static let scales = (baseline: 1_000_000.0, fieldOfView: 180_000.0 / .pi, disparity: 10_000.0)

    fileprivate init(_ spatial: AVSpatialVideoConfiguration) {
        self.init(
            baseline: spatial.cameraSystemBaseline.map { micrometers in Double(micrometers) / Self.scales.baseline },
            fieldOfView: spatial.horizontalFieldOfView.map { degrees in Double(degrees) / Self.scales.fieldOfView },
            disparity: spatial.disparityAdjustment.map { share in Double(share) / Self.scales.disparity })
    }

    fileprivate var properties: [CFString: Any] {
        let eyes = ImageFrame.Eye.allCases.map(\.rawValue)
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_MVHEVCVideoLayerIDs: eyes, kVTCompressionPropertyKey_MVHEVCViewIDs: eyes, kVTCompressionPropertyKey_MVHEVCLeftAndRightViewIDs: eyes,
            kVTCompressionPropertyKey_HasLeftStereoEyeView: true, kVTCompressionPropertyKey_HasRightStereoEyeView: true
        ]
        properties[kVTCompressionPropertyKey_StereoCameraBaseline] = baseline.map { meters in (meters * Self.scales.baseline).rounded() }
        properties[kVTCompressionPropertyKey_HorizontalFieldOfView] = fieldOfView.map { radians in (radians * Self.scales.fieldOfView).rounded() }
        properties[kVTCompressionPropertyKey_HorizontalDisparityAdjustment] = disparity.map { share in (share * Self.scales.disparity).rounded() }
        return properties
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [UInt16] { fileprivate var bytes: Data { Data(flatMap { number in [UInt8(truncatingIfNeeded: number >> 8), UInt8(truncatingIfNeeded: number)] }) } }

extension Sequence<UInt8> { fileprivate var number: UInt32 { reduce(0) { number, byte in (number << 8) + UInt32(byte) } } }

// --- [WRITTEN_CLIPS]

extension CMFormatDescription {
    private func stated<Value>(_ key: Extensions.Key, as _: Value.Type = Value.self) -> Value? { extensions[key]?.propertyListRepresentation as? Value }

    private var hdrHeadroom: Float {
        let content = stated(.contentLightLevelInfo, as: Data.self).map { levels in Float(levels.prefix(2).number) }
        let display = stated(.masteringDisplayColorVolume, as: Data.self).map { volume in Float(volume.dropFirst(16).prefix(4).number) / masteringScale }
        let peak = [content, display].compacted().first { level in level > 0 }
        return ClipEncoding.Range.hdr10(peak: peak ?? 1_000).headroom
    }

    var clipFormat: (encoding: ClipEncoding, headroom: Float) {
        let code = mediaSubType.rawValue
        let record = (stated(.sampleDescriptionExtensionAtoms, as: [String: Any].self)?["hvcC"] as? Data).map(Array.init) ?? []
        let bits: Int = record.count > 17 ? 8 + Int(record[17] & 7) : code == kCMVideoCodecType_H264 ? 8 : 10
        let depth: Int = stated(.bitsPerComponent) ?? bits
        let (isDeep, chroma) = (depth > UInt8.bitWidth, record.count > 16 ? record[16] & 3 : 1)
        let held = ClipEncoding.Codec.allCases.last { codec in
            let codes = [codec.type, codec.withAlpha].compactMap { type in type?.rawValue.utf8.number }
            return codec.isDeep == isDeep && (codec != .hevc422 || chroma == 2) && codes.contains(code)
        }
        let codec = held ?? (isDeep ? .hevc10 : .hevc)
        let holdsAlpha: Bool = code == kCMVideoCodecType_HEVCWithAlpha || !codec.isSubsampled && stated(.depth, as: Int.self) == 32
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
        let isStereo = [Extensions.Key.hasLeftStereoEyeView, .hasRightStereoEyeView].allSatisfy { key in stated(key, as: Bool.self) == true }
        let isFull = stated(.fullRangeVideo, as: Bool.self) == true && codec.full != nil
        let encoding = ClipEncoding(
            codec: isClear && codec.withAlpha == nil ? .proRes4444 : codec, range: range, alpha: isClear ? isStraight ? .straight : .premultiplied : .opaque, usesFullLevels: !isClear && isFull,
            stereo: isStereo ? ClipEncoding.Stereo(AVSpatialVideoConfiguration(formatDescription: self)) : nil)
        return (encoding, transfer == .smpte_ST_2084_PQ ? hdrHeadroom : range.headroom)
    }
}
