internal import AVFoundation
public import CoreGraphics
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

    static let semanticMattes: Set<Self> = [
        .semanticSegmentationSkinMatte, .semanticSegmentationHairMatte, .semanticSegmentationTeethMatte, .semanticSegmentationGlassesMatte, .semanticSegmentationSkyMatte
    ]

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
            tags = metadata.flatMap { value in
                unsafe CFGetTypeID(value) == CGImageMetadataGetTypeID() ? CGImageMetadataCreateXMPData(unsafeDowncast(value, to: CGImageMetadata.self), nil) as Data? : nil
            }
            colorSpace = space.flatMap { value in unsafe CFGetTypeID(value) == CGColorSpace.typeID ? unsafeDowncast(value, to: CGColorSpace.self) : nil }
        case nil: return nil
        }
    }

    public var info: CFDictionary {
        var info: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: pixels, kCGImageAuxiliaryDataInfoDataDescription: layout]
        info[kCGImageAuxiliaryDataInfoMetadata] = metadata
        info[kCGImageAuxiliaryDataInfoColorSpace] = colorSpace
        return info as CFDictionary
    }

    var metadata: CGImageMetadata? { tags.flatMap { tags in CGImageMetadataCreateFromXMPData(tags as CFData) } }

    func turned(by orientation: CGImagePropertyOrientation, as kind: AuxiliaryImageKind) -> Self? {
        let own = info as? [AnyHashable: Any] ?? [:]
        let turned: [AnyHashable: Any]? =
            switch kind {
            case _ where orientation == .up: own
            case .depth, .disparity: unsafe (try? AVDepthData(fromDictionaryRepresentation: own))?.applyingExifOrientation(orientation).dictionaryRepresentation(forAuxiliaryDataType: nil)
            case .portraitEffectsMatte:
                unsafe (try? AVPortraitEffectsMatte(fromDictionaryRepresentation: own))?.applyingExifOrientation(orientation).dictionaryRepresentation(forAuxiliaryDataType: nil)
            case _ where AuxiliaryImageKind.semanticMattes.contains(kind):
                unsafe (try? AVSemanticSegmentationMatte(fromImageSourceAuxiliaryDataType: kind.identifier, dictionaryRepresentation: own))?.applyingExifOrientation(orientation)
                    .dictionaryRepresentation(forAuxiliaryDataType: nil)
            default: nil
            }
        return turned.flatMap { info in Self(info as CFDictionary) }
    }
}
