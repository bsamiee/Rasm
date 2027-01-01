internal import AVFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
public import ImageIO
internal import Rendering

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

    static func listed(in contents: [CFString: Any]) -> Set<Self> {
        let listed = contents[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? []
        return Set(listed.lazy.compactMap { entry in (entry[kCGImagePropertyAuxiliaryDataType] as? String).map { kind in Self(kind as CFString) } })
    }
}

public struct AuxiliaryImage: Sendable {
    public let pixels: Data
    public let layout: [String: Int]
    public let colorSpace: CGColorSpace?
    private let colorSpaceName: String?
    private let tags: Data?

    public init?(_ info: CFDictionary) {
        let info = info as? [CFString: Any] ?? [:]
        let layout = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any] ?? [:]
        colorSpaceName = layout[kCGImagePropertyNamedColorSpace as String] as? String
        switch info[kCGImageAuxiliaryDataInfoData] as? Data {
        case let pixels?:
            (self.pixels, self.layout) = (pixels, layout.compactMapValues { value in value as? Int })
            tags = info[kCGImageAuxiliaryDataInfoMetadata].flatMap { value in
                let metadata = value as CFTypeRef
                return unsafe CFGetTypeID(metadata) == CGImageMetadataGetTypeID() ? CGImageMetadataCreateXMPData(unsafeDowncast(metadata, to: CGImageMetadata.self), nil) as Data? : nil
            }
            colorSpace = info[kCGImageAuxiliaryDataInfoColorSpace].flatMap { value in
                let space = value as CFTypeRef
                return unsafe CFGetTypeID(space) == CGColorSpace.typeID ? unsafeDowncast(space, to: CGColorSpace.self) : nil
            }
        case nil: return nil
        }
    }

    public var info: CFDictionary {
        var description: [String: Any] = layout
        description[kCGImagePropertyNamedColorSpace as String] = colorSpaceName
        var info: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: pixels, kCGImageAuxiliaryDataInfoDataDescription: description]
        info[kCGImageAuxiliaryDataInfoMetadata] = metadata
        info[kCGImageAuxiliaryDataInfoColorSpace] = colorSpace
        return info as CFDictionary
    }

    public var metadata: CGImageMetadata? { tags.flatMap { tags in CGImageMetadataCreateFromXMPData(tags as CFData) } }

    init(_ info: CFDictionary, turnedBy orientation: CGImagePropertyOrientation, as kind: AuxiliaryImageKind) throws(RenderingError) {
        func oriented() throws(RenderingError) -> CFDictionary {
            let own = try RenderingError.require(info as? [AnyHashable: Any], or: .unreadable(nil))
            let representation: [AnyHashable: Any]? = try RenderingError.bridging(as: RenderingError.interrupted) {
                switch kind {
                case .depth, .disparity: try unsafe AVDepthData(fromDictionaryRepresentation: own).applyingExifOrientation(orientation).dictionaryRepresentation(forAuxiliaryDataType: nil)
                case .portraitEffectsMatte:
                    try unsafe AVPortraitEffectsMatte(fromDictionaryRepresentation: own).applyingExifOrientation(orientation).dictionaryRepresentation(forAuxiliaryDataType: nil)
                case .semanticSegmentationSkinMatte, .semanticSegmentationHairMatte, .semanticSegmentationTeethMatte, .semanticSegmentationGlassesMatte, .semanticSegmentationSkyMatte:
                    try unsafe AVSemanticSegmentationMatte(fromImageSourceAuxiliaryDataType: kind.identifier, dictionaryRepresentation: own).applyingExifOrientation(orientation)
                        .dictionaryRepresentation(forAuxiliaryDataType: nil)
                default: throw RenderingError.refused(.init(.unsupported, stating: "Cannot orient the auxiliary image \(kind.identifier)"))
                }
            }
            return try RenderingError.require(representation, or: .unreadable(nil)) as CFDictionary
        }
        self = try RenderingError.require(Self(orientation == .up ? info : oriented()), or: .unreadable(nil, as: kind.identifier as String))
    }
}
