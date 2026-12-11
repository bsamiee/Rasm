public import CoreGraphics
public import Errors
public import Foundation
internal import ImageIO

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

    public func properties() throws(DomainError<ImagingReason>) -> ImageProperties {
        let source = try openSource()
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            throw DomainError<ImagingReason>(subject: subjectDescription, reason: .unreadableImage)
        }
        let auxiliary = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kCGImageAuxiliaryDataTypeHDRGainMap)
        return ImageProperties(
            pixelWidth: properties[kCGImagePropertyPixelWidth] as? Int ?? 0,
            pixelHeight: properties[kCGImagePropertyPixelHeight] as? Int ?? 0,
            orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
            hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false,
            colorProfileName: properties[kCGImagePropertyProfileName] as? String,
            hasHDRGainMap: auxiliary != nil,
        )
    }

    @concurrent
    public func decode(maximumPixelDimension: Int) async throws(DomainError<ImagingReason>) -> CGImage {
        guard maximumPixelDimension > 0 else {
            throw DomainError<ImagingReason>(subject: subjectDescription, reason: .invalidInput("maximum pixel dimension \(maximumPixelDimension) must be positive"))
        }
        try checkImagingCancellation(subject: subjectDescription)
        let source = try openSource()
        try checkImagingCancellation(subject: subjectDescription)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary) else {
            throw DomainError<ImagingReason>(subject: subjectDescription, reason: .unreadableImage)
        }
        try checkImagingCancellation(subject: subjectDescription)
        return thumbnail
    }

    // --- [IMAGE_SOURCE]

    private var subjectDescription: String {
        switch self {
            case .file(let url): url.lastPathComponent
            case .data(let data): "Data(\(data.count) bytes)"
        }
    }

    private func openSource() throws(DomainError<ImagingReason>) -> CGImageSource {
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
                case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
                case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            }
        guard let source else {
            throw DomainError<ImagingReason>(subject: subjectDescription, reason: .unreadableImage)
        }
        return source
    }
}
