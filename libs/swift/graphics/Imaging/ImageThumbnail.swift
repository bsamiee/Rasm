public import CoreGraphics
public import Foundation
import ImageIO

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageProperties: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: Int
    public let hasAlpha: Bool
    public let colorProfileName: String?
    public let hasHDRGainMap: Bool
}

public enum ImageThumbnail: Sendable {
    case file(URL)
    case data(Data)

    // --- [OPERATIONS]

    public func properties() throws(ImagingError) -> ImageProperties {
        let source = try openSource()
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let raw = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            throw ImagingError(subject: subjectDescription, reason: .unreadableImage)
        }
        let auxiliary = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kCGImageAuxiliaryDataTypeHDRGainMap)
        return ImageProperties(
            pixelWidth: raw[kCGImagePropertyPixelWidth] as? Int ?? 0,
            pixelHeight: raw[kCGImagePropertyPixelHeight] as? Int ?? 0,
            orientation: raw[kCGImagePropertyOrientation] as? Int ?? 1,
            hasAlpha: raw[kCGImagePropertyHasAlpha] as? Bool ?? false,
            colorProfileName: raw[kCGImagePropertyProfileName] as? String,
            hasHDRGainMap: auxiliary != nil,
        )
    }

    @concurrent
    public func decode(maximumPixelDimension: Int) async throws(ImagingError) -> CGImage {
        guard maximumPixelDimension > 0 else {
            throw ImagingError(subject: subjectDescription, reason: .invalidDimension(width: maximumPixelDimension, height: maximumPixelDimension))
        }
        guard !Task.isCancelled else {
            throw ImagingError(subject: subjectDescription, reason: .cancelled)
        }
        let source = try openSource()
        guard !Task.isCancelled else {
            throw ImagingError(subject: subjectDescription, reason: .cancelled)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary) else {
            throw ImagingError(subject: subjectDescription, reason: .unreadableImage)
        }
        guard !Task.isCancelled else {
            throw ImagingError(subject: subjectDescription, reason: .cancelled)
        }
        return thumbnail
    }

    // --- [IMAGE_SOURCE]

    private var subjectDescription: String {
        switch self {
            case .file(let url): url.lastPathComponent
            case .data(let data): "Data(\(data.count) bytes)"
        }
    }

    private func openSource() throws(ImagingError) -> CGImageSource {
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
                case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
                case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            }
        guard let source else {
            throw ImagingError(subject: subjectDescription, reason: .unreadableImage)
        }
        return source
    }
}
