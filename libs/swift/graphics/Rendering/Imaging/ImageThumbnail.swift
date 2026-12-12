public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Encoding
public import Foundation
internal import ImageIO
package import System
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageProperties: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: Int
    public let hasAlpha: Bool
    public let colorProfileName: String?
    public let hasHDRGainMap: Bool
    public let frameIndex: Int
    public let frameCount: Int
}

public enum ImageThumbnail: Equatable, Sendable {
    case file(URL)
    case data(Data)

    public enum Frames: Sendable {
        case primary
        case index(Int)
        case all
    }

    // --- [OPERATIONS]

    public func properties(at requestedIndex: Int? = nil) throws(DomainError<ImagingReason>) -> ImageProperties {
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let properties = try properties(of: source, at: index)
        let hasGainMap = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap].contains { kind in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind) != nil }
        return ImageProperties(
            pixelWidth: properties[kCGImagePropertyPixelWidth] as? Int ?? 0, pixelHeight: properties[kCGImagePropertyPixelHeight] as? Int ?? 0,
            orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1, hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false,
            colorProfileName: properties[kCGImagePropertyProfileName] as? String, hasHDRGainMap: hasGainMap, frameIndex: index, frameCount: CGImageSourceGetCount(source))
    }

    @concurrent public func decode(maximumPixelDimension: Int, at requestedIndex: Int? = nil, range: DynamicRangeMode? = nil) async throws(DomainError<ImagingReason>) -> CGImage {
        switch maximumPixelDimension {
        case 1...: ()
        default: throw .init(subject: subjectDescription, reason: .invalidInput("maximum pixel dimension \(maximumPixelDimension) must be positive"))
        }
        try checkImagingCancellation(subject: subjectDescription)
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        try checkImagingCancellation(subject: subjectDescription)
        let options = decodeOptions(range).merging([
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension
        ]) { _, supplied in supplied }
        let thumbnail = try read(CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary))
        try checkImagingCancellation(subject: subjectDescription)
        return thumbnail
    }

    @concurrent public func revision(at requestedIndex: Int? = nil, range: DynamicRangeMode? = nil) async throws(DomainError<ImagingReason>) -> RasterRevision {
        try checkImagingCancellation(subject: subjectDescription)
        let version = fileVersion
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let rawOrientation = try properties(of: source, at: index)[kCGImagePropertyOrientation] as? UInt32
        let orientation = rawOrientation.flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        try checkImagingCancellation(subject: subjectDescription)
        let options = decodeOptions(range ?? .edr(headroom: 1))
        let pixels = try read(CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary))
        let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil)
        try checkImagingCancellation(subject: subjectDescription)
        return switch fileVersion {
        case version: try RasterRevision(CIImage(cgImage: pixels).oriented(orientation), metadata: metadata, layout: pixels.bitsPerComponent > 8 ? .rgba16Float : nil)
        default: throw .init(subject: subjectDescription, reason: .cancelled)
        }
    }

    public func writeOriginal(to url: URL, as type: UTType, frames: Frames = .primary) throws(DomainError<ImagingReason>) {
        try checkImagingCancellation(subject: subjectDescription)
        let source = try openSource()
        let indices: Range<Int>
        switch frames {
        case .primary:
            let primary = try index(nil, in: source)
            indices = primary..<(primary + 1)
        case .index(let requested):
            let selected = try index(requested, in: source)
            indices = selected..<(selected + 1)
        case .all: indices = 0..<CGImageSourceGetCount(source)
        }
        try withImageDestination(to: url, as: type, count: indices.count) { destination, subject throws(DomainError<ImagingReason>) in
            switch (frames, CGImageSourceCopyProperties(source, nil)) {
            case (.all, let properties?): CGImageDestinationSetProperties(destination, properties)
            default: break
            }
            let options = [kCGImageDestinationPreserveGainMap: true] as CFDictionary
            _ = try indices.map { index throws(DomainError<ImagingReason>) in
                try checkImagingCancellation(subject: subject)
                CGImageDestinationAddImageFromSource(destination, source, index, options)
            }
            try destination.finish(subject: subject)
        }
    }

    // --- [IMAGE_SOURCE]

    private var subjectDescription: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .data(let data): "Data(\(data.count) bytes)"
        }
    }

    package var fileVersion: Stat? {
        switch self {
        case .file(let url):
            FilePath(url).flatMap { path in
                (try? path.stat()).map { status in
                    var revision = status
                    revision.st_atim = status.st_mtim
                    return revision
                }
            }
        default: nil
        }
    }

    private func index(_ requestedIndex: Int?, in source: CGImageSource) throws(DomainError<ImagingReason>) -> Int {
        let resolved = requestedIndex ?? CGImageSourceGetPrimaryImageIndex(source)
        return switch resolved {
        case 0..<CGImageSourceGetCount(source): resolved
        default: throw .init(subject: subjectDescription, reason: .invalidInput("Image index \(resolved) is outside the source"))
        }
    }

    private func openSource() throws(DomainError<ImagingReason>) -> CGImageSource {
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
            case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
            case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            }
        return try read(source)
    }

    private func properties(of source: CGImageSource, at index: Int) throws(DomainError<ImagingReason>) -> [CFString: Any] {
        try read(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
    }

    private func decodeOptions(_ range: DynamicRangeMode?) -> [CFString: Any] {
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true]
        options[kCGImageSourceDecodeRequest] = range.map { $0.isExtended ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR }
        options[kCGImageSourceShouldAllowFloat] = range.map(\.isExtended)
        return options
    }

    private func read<Value>(_ value: Value?) throws(DomainError<ImagingReason>) -> Value {
        switch value {
        case let value?: value
        case nil: throw .init(subject: subjectDescription, reason: .unreadableImage)
        }
    }
}
