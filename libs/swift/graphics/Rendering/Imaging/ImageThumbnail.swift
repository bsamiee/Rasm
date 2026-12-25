internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Foundation
public import ImageIO
package import System
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct AuxiliaryImageKind: Hashable, Sendable {
    public static let depth = Self(kCGImageAuxiliaryDataTypeDepth)
    public static let disparity = Self(kCGImageAuxiliaryDataTypeDisparity)
    public static let portraitEffectsMatte = Self(kCGImageAuxiliaryDataTypePortraitEffectsMatte)
    public static let semanticSegmentationSkinMatte = Self(kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte)
    public static let semanticSegmentationHairMatte = Self(kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte)
    public static let semanticSegmentationTeethMatte = Self(kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte)
    public static let semanticSegmentationGlassesMatte = Self(kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte)
    public static let semanticSegmentationSkyMatte = Self(kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte)
    public static let hdrGainMap = Self(kCGImageAuxiliaryDataTypeHDRGainMap)
    public static let isoGainMap = Self(kCGImageAuxiliaryDataTypeISOGainMap)

    private let value: String

    public init(_ identifier: CFString) { value = identifier as String }

    public var identifier: CFString { value as CFString }
}

public struct ImageProperties: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: CGImagePropertyOrientation
    public let hasAlpha: Bool
    public let colorProfileName: String?
    public let hasHDRGainMap: Bool
    public let frameIndex: Int
    public let frameCount: Int
}

public enum ImageThumbnail: Equatable, Sendable {
    public enum Frames: Sendable {
        case primary
        case index(Int)
        case all
    }

    case file(URL)
    case data(Data)

    private var url: URL? {
        switch self {
        case .file(let url): url
        case .data: nil
        }
    }

    package var fileVersion: Stat? {
        switch self {
        case .file(let url):
            FilePath(url).flatMap { path in
                switch Result(catching: { try path.stat() }) {
                case .success(let status):
                    var revision = status
                    revision.st_atim = status.st_mtim
                    return revision
                case .failure: return nil
                }
            }
        default: nil
        }
    }

    private func openSource() throws(RenderingError) -> CGImageSource {
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
            case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
            case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            }
        return try read(source)
    }

    private func index(_ requestedIndex: Int?, in source: CGImageSource) throws(RenderingError) -> Int {
        let resolved = requestedIndex ?? CGImageSourceGetPrimaryImageIndex(source)
        return switch resolved {
        case 0..<CGImageSourceGetCount(source): resolved
        default: throw .unmet(.parameters)
        }
    }

    private func read<Value>(_ value: Value?) throws(RenderingError) -> Value {
        switch value {
        case let value?: value
        case nil: throw .unreadableImage(url)
        }
    }

    // --- [METADATA]

    public func properties(at requestedIndex: Int? = nil) throws(RenderingError) -> ImageProperties {
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let (properties, orientation) = try properties(of: source, at: index)
        let hasGainMap = [AuxiliaryImageKind.hdrGainMap, .isoGainMap].contains { kind in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier) != nil }
        return ImageProperties(
            pixelWidth: properties[kCGImagePropertyPixelWidth] as? Int ?? 0, pixelHeight: properties[kCGImagePropertyPixelHeight] as? Int ?? 0, orientation: orientation,
            hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false, colorProfileName: properties[kCGImagePropertyProfileName] as? String, hasHDRGainMap: hasGainMap, frameIndex: index,
            frameCount: CGImageSourceGetCount(source))
    }

    public func auxiliaryData(ofType type: AuxiliaryImageKind, at requestedIndex: Int? = nil) throws(RenderingError) -> CFDictionary? {
        try RenderingError.checkCancellation()
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let data = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type.identifier)
        try RenderingError.checkCancellation()
        return data
    }

    private func properties(of source: CGImageSource, at index: Int) throws(RenderingError) -> ([CFString: Any], CGImagePropertyOrientation) {
        let values = try read(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
        return (values, (values[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up)
    }

    // --- [DECODING]

    @concurrent public func decode(
        maximumPixelDimension: Int, at requestedIndex: Int? = nil, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.require(maximumPixelDimension > 0, .parameters)
        try RenderingError.checkCancellation()
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        try admit(properties(of: source, at: index).0, range: range, within: memory)
        try RenderingError.checkCancellation()
        let options = decodeOptions(range).merging([
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension
        ]) { _, supplied in supplied }
        let thumbnail = try read(CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary))
        try RenderingError.checkCancellation()
        return thumbnail
    }

    @concurrent public func revision(at requestedIndex: Int? = nil, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> RasterRevision {
        try RenderingError.checkCancellation()
        let version = fileVersion
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let (properties, orientation) = try properties(of: source, at: index)
        try admit(properties, range: range, within: memory)
        try RenderingError.checkCancellation()
        let options = decodeOptions(range ?? .edr(headroom: 1))
        let pixels = try read(CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary))
        let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil)
        try RenderingError.checkCancellation()
        return switch fileVersion {
        case version: try RasterRevision(CIImage(cgImage: pixels).oriented(orientation), metadata: metadata, layout: pixels.bitsPerComponent > 8 ? .rgba16Float : nil)
        default: throw .cancelled
        }
    }

    private func admit(_ properties: [CFString: Any], range: DynamicRangeMode?, within memory: PixelBudget) throws(RenderingError) {
        let (width, height) = try (read(properties[kCGImagePropertyPixelWidth] as? Int), read(properties[kCGImagePropertyPixelHeight] as? Int))
        let depth = max((properties[kCGImagePropertyDepth] as? Int ?? 8) / 8, range?.isExtended == true ? 2 : 1)
        try memory.admit(width: width, height: height, bytesPerPixel: 4 * depth)
    }

    private func decodeOptions(_ range: DynamicRangeMode?) -> [CFString: Any] {
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true]
        options[kCGImageSourceDecodeRequest] = range.map { $0.isExtended ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR }
        options[kCGImageSourceShouldAllowFloat] = range.map(\.isExtended)
        return options
    }

    // --- [ENCODING]

    public func writeOriginal(to url: URL, as type: UTType, frames: Frames = .primary) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let source = try openSource()
        let selected: Int? =
            switch frames {
            case .primary: try index(nil, in: source)
            case .index(let requested): try index(requested, in: source)
            case .all: nil
            }
        let indices = selected.map { $0..<($0 + 1) } ?? 0..<CGImageSourceGetCount(source)
        let options: CFDictionary? =
            switch frames {
            case .all where [UTType.heif, .heic, .heics].contains(type): [kCGImagePropertyPrimaryImage: try index(nil, in: source)] as CFDictionary
            default: nil
            }
        try withImageDestination(to: url, as: type, count: indices.count, options: options) { destination, _ throws(RenderingError) in
            switch (frames, CGImageSourceCopyProperties(source, nil)) {
            case (.all, let properties?): CGImageDestinationSetProperties(destination, properties)
            default: ()
            }
            let options = [kCGImageDestinationPreserveGainMap: true] as CFDictionary
            _ = try indices.map { index throws(RenderingError) in
                try RenderingError.checkCancellation()
                CGImageDestinationAddImageFromSource(destination, source, index, options)
            }
            try destination.finish()
        }
    }
}
