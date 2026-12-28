internal import AVFoundation
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreVideo
public import Foundation
internal import ImageIO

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

    static let gainMaps: Set<Self> = [.hdrGainMap, .isoGainMap]

    private let value: String

    public init(_ identifier: CFString) { value = identifier as String }

    public var identifier: CFString { value as CFString }
}

public struct AuxiliaryImage: Sendable {
    public let pixels: Data
    public let layout: [String: Int]
    public let colorSpace: CGColorSpace?
    private let tags: Data?

    public init?(_ info: CFDictionary) {
        let info = info as? [CFString: Any] ?? [:]
        let layout = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any] ?? [:]
        let metadata = info[kCGImageAuxiliaryDataInfoMetadata].map { value in value as CFTypeRef }
        let space = info[kCGImageAuxiliaryDataInfoColorSpace].map { value in value as CFTypeRef }
        switch info[kCGImageAuxiliaryDataInfoData] as? Data {
        case let pixels?:
            (self.pixels, self.layout) = (pixels, layout.compactMapValues { value in value as? Int })
            tags = metadata.flatMap { value in unsafe CFGetTypeID(value) == CGImageMetadataGetTypeID() ? CGImageMetadataCreateXMPData(unsafeDowncast(value, to: CGImageMetadata.self), nil) as Data? : nil }
            colorSpace = space.flatMap { value in unsafe CFGetTypeID(value) == CGColorSpace.typeID ? unsafeDowncast(value, to: CGColorSpace.self) : nil }
        case nil: return nil
        }
    }

    public var info: CFDictionary {
        var info: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: pixels, kCGImageAuxiliaryDataInfoDataDescription: layout]
        info[kCGImageAuxiliaryDataInfoMetadata] = tags.flatMap { tags in CGImageMetadataCreateFromXMPData(tags as CFData) }
        info[kCGImageAuxiliaryDataInfoColorSpace] = colorSpace
        return info as CFDictionary
    }

    // --- [PICTURE]

    public var image: CIImage? {
        let format: CIFormat? =
            switch layout[kCGImagePropertyPixelFormat as String].map({ code in OSType(truncatingIfNeeded: code) }) {
            case kCVPixelFormatType_DepthFloat16?, kCVPixelFormatType_DisparityFloat16?, kCVPixelFormatType_OneComponent16Half?: .Rh
            case kCVPixelFormatType_DepthFloat32?, kCVPixelFormatType_DisparityFloat32?, kCVPixelFormatType_OneComponent32Float?: .Rf
            case kCVPixelFormatType_OneComponent8?: .R8
            default: nil
            }
        return switch (format, layout[kCGImagePropertyWidth as String], layout[kCGImagePropertyHeight as String], layout[kCGImagePropertyBytesPerRow as String]) {
        case (let format?, let width?, let height?, let row?) where height > 0 && pixels.count >= row * height:
            CIImage(bitmapData: pixels, bytesPerRow: row, size: CGSize(width: width, height: height), format: format, colorSpace: nil)
        default: nil
        }
    }

    func turned(by orientation: CGImagePropertyOrientation, as kind: AuxiliaryImageKind) -> Self? {
        let own = info as? [AnyHashable: Any] ?? [:]
        let turned: [AnyHashable: Any]? =
            switch kind {
            case _ where orientation == .up: own
            case .depth, .disparity: unsafe (try? AVDepthData(fromDictionaryRepresentation: own))?.applyingExifOrientation(orientation).dictionaryRepresentation(forAuxiliaryDataType: nil)
            case .portraitEffectsMatte:
                unsafe (try? AVPortraitEffectsMatte(fromDictionaryRepresentation: own))?.applyingExifOrientation(orientation).dictionaryRepresentation(forAuxiliaryDataType: nil)
            default:
                unsafe (try? AVSemanticSegmentationMatte(fromImageSourceAuxiliaryDataType: kind.identifier, dictionaryRepresentation: own))?.applyingExifOrientation(orientation)
                    .dictionaryRepresentation(forAuxiliaryDataType: nil)
            }
        return turned.flatMap { info in Self(info as CFDictionary) }
    }
}
