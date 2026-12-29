internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Darwin
public import Foundation
public import ImageIO
internal import MemberwiseInit
public import Rendering
internal import System
public import UniformTypeIdentifiers

// --- [VALUES] --------------------------------------------------------------------------

private let supportedImageTypes = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageEncoding: Sendable {
    public enum Range: Sendable {
        case preserve
        case sdr
        case isoHDR
        case isoGainMap(base: CGColorSpace? = nil, subsampling: Int? = nil)

        fileprivate var request: CFString? {
            switch self {
            case .preserve: nil
            case .sdr: kCGImageDestinationEncodeToSDR
            case .isoHDR: kCGImageDestinationEncodeToISOHDR
            case .isoGainMap: kCGImageDestinationEncodeToISOGainmap
            }
        }

        fileprivate var options: [CFString: Any]? {
            switch self {
            case .preserve, .sdr, .isoHDR, .isoGainMap(nil, nil): return nil
            case .isoGainMap(let base, let subsampling):
                var options: [CFString: Any] = [:]
                options[kCGImageDestinationEncodeBaseColorSpace] = base?.name
                options[kCGImageDestinationEncodeGainMapSubsampleFactor] = subsampling
                return options
            }
        }

        fileprivate var requiresFloat: Bool {
            switch self {
            case .preserve, .sdr: false
            case .isoHDR, .isoGainMap: true
            }
        }
    }

    public enum Metadata: Sendable {
        case preserve(location: Bool = true)
        case remove
        case tags(xmp: Data)

        public static func replace(_ metadata: CGImageMetadata) -> Self { .tags(xmp: CGImageMetadataCreateXMPData(metadata, nil) as Data? ?? Data()) }

        fileprivate func resolved(from own: CGImageMetadata?) -> CGImageMetadata? {
            switch self {
            case .preserve(true): own
            case .preserve(false): own?.withoutLocation
            case .remove: nil
            case .tags(let xmp): CGImageMetadataCreateFromXMPData(xmp as CFData)
            }
        }
    }

    public var type: UTType? = nil
    public var quality: Double = 0.92
    public var range: Range = .preserve
    public var longestSide: Int? = nil
    public var background: CGColor? = nil
    public var metadata: Metadata = .preserve()
    public var convertsForOlderDevices: Bool = false
    public var embedsThumbnail: Bool = false
    public var keepsAuxiliaryImages: Bool = true
    public var auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UTType { var holdsAuxiliaryImages: Bool { [UTType.jpeg, .heic, .heif].contains(self) } }

// --- [RASTER_REVISIONS]

extension RasterRevision {
    @concurrent public func export(
        to url: URL, as encoding: ImageEncoding = ImageEncoding(), region: CGRect? = nil, layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil, context: CIContext? = nil,
        maximumStripBytes: Int = 4_194_304, within disk: PixelBudget? = nil
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let type = encoding.type ?? UTType(filenameExtension: url.pathExtension) ?? .png
        try requireDestination(url, as: type, count: 1)
        let (extent, width, height) = try pixelBounds(in: region).finitePixelExtent()
        let (layout, space) = stored(image(in: extent), as: layout ?? (encoding.range.requiresFloat ? self.layout.covering(.edr(headroom: 1)) : nil), in: colorSpace)
        try RenderingError.require(!encoding.range.requiresFloat || layout.isFloating, .parameters)
        let folder = FileManager.default.temporaryDirectory
        let budget: PixelBudget =
            switch disk {
            case let disk?: disk
            case nil: try PixelBudget(ofVolumeHolding: folder)
            }
        try budget.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
        let renderContext = context ?? ImagingContextCache.displayP3(for: layout)
        let stripRows = min(height, max(1, maximumStripBytes / (width * layout.bytesPerPixel)))
        let staging = folder.appending(path: UUID().uuidString)
        defer { _ = Result { try FileManager.default.removeItem(at: staging) } }
        let file = try RenderingError.bridging(as: RenderingError.unwritten) {
            try Data().write(to: staging, options: .withoutOverwriting)
            return try FileHandle(forWritingTo: staging)
        }
        defer { _ = Result { try file.close() } }
        try await stride(from: 0, to: height, by: stripRows).async.forEach { stripStart async throws(RenderingError) in
            let rowCount = min(stripRows, height - stripStart)
            let strip = CGRect(x: extent.minX, y: extent.maxY - CGFloat(stripStart + rowCount), width: CGFloat(width), height: CGFloat(rowCount))
            let picture = image(in: strip)
            let shown =
                switch (encoding.range, picture.contentHeadroom) {
                case (.sdr, let headroom) where headroom > 1: try PixelContract.sdr.mapHighlights(picture, using: .compress(sourceHeadroom: headroom))
                default: picture
                }
            let samples = try await renderContext.samples(UInt8.self, perPixel: layout.bytesPerPixel, of: shown, in: strip, format: layout.ciFormat) { destination in
                destination.colorSpace = space
                destination.alphaMode = layout.isGray && layout.isOpaque ? .none : .premultiplied
                destination.isFlipped = true
            }
            try RenderingError.bridging(as: RenderingError.unwritten) { try file.write(contentsOf: samples) }
        }
        let pixels = try RenderingError.bridging(as: RenderingError.unwritten) { try Data(contentsOf: staging, options: .alwaysMapped) }
        let rendered: CGImage =
            switch layout.image(of: pixels, width: width, height: height, in: space) {
            case let bitmap? where layout.isFloating: bitmap.copyWithCalculatedHDRStats() ?? bitmap
            case let bitmap?: bitmap
            case nil: throw .unwritten(nil)
            }
        let own = encoding.keepsAuxiliaryImages && type.holdsAuxiliaryImages && extent == bounds ? auxiliaryImages : [:]
        try await withImageDestination(to: url, as: type, count: 1) { destination, file throws(RenderingError) in
            try destination.write(rendered, as: encoding, into: type, metadata: encoding.metadata.resolved(from: metadata), auxiliaryImages: own, orientation: .up, context: renderContext) {
                CGImageSourceCreateWithURL(file as CFURL, nil)
            }
        }
    }
}

extension CGImage {
    public func encoded(as encoding: ImageEncoding = ImageEncoding()) throws(RenderingError) -> Data {
        let encoded = NSMutableData()
        let type = encoding.type ?? .png
        switch supportedImageTypes.contains(type.identifier) ? CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) : nil {
        case let destination?:
            try destination.write(self, as: encoding, into: type, metadata: encoding.metadata.resolved(from: nil), auxiliaryImages: [:], orientation: nil) {
                CGImageSourceCreateWithData(encoded as Data as CFData, nil)
            }
            return encoded as Data
        case nil: throw .unwritten(nil)
        }
    }
}

// --- [FILES]

package func deliver(to folder: URL, _ write: (URL) async throws(RenderingError) -> [String]) async throws(RenderingError) -> [URL] {
    let manager = FileManager.default
    try RenderingError.checkCancellation()
    let staging = try RenderingError.bridging(as: RenderingError.unwritten) { try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true) }
    defer { _ = Result { try manager.removeItem(at: staging) } }
    return try await write(staging).map { name throws(RenderingError) in
        try RenderingError.checkCancellation()
        let url = folder.appending(component: name)
        switch (FilePath(staging.appending(component: name)), FilePath(url)) {
        case (let source?, let destination?):
            let error: Errno? = unsafe source.withPlatformString { sourcePath in
                unsafe destination.withPlatformString { destinationPath in unsafe Darwin.rename(sourcePath, destinationPath) == 0 ? nil : Errno(rawValue: errno) }
            }
            switch error {
            case let error?: throw .unwritten(error as NSError)
            case nil: return url
            }
        default: throw .unwritten(nil)
        }
    }
}

func writeFile(at url: URL, _ write: (URL) async throws(RenderingError) -> Void) async throws(RenderingError) {
    _ = try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
        try await write(staging.appending(component: url.lastPathComponent))
        return [url.lastPathComponent]
    }
}

private func requireDestination(_ url: URL, as type: UTType, count: Int) throws(RenderingError) {
    try RenderingError.require(url.isFileURL && count > 0, .parameters)
    try RenderingError.require(supportedImageTypes.contains(type.identifier), .unsupported, stating: "\(url.lastPathComponent): \(type.identifier) is no format pictures are written in")
}

func withImageDestination(to url: URL, as type: UTType, count: Int, options: CFDictionary? = nil, _ write: (CGImageDestination, URL) throws(RenderingError) -> Void) async throws(RenderingError) {
    try requireDestination(url, as: type, count: count)
    try await writeFile(at: url) { file throws(RenderingError) in
        switch CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, count, options) {
        case let destination?: try write(destination, file)
        case nil: throw .unwritten(nil)
        }
    }
}

// --- [IMAGE_DESTINATIONS]

extension CGImageMetadata {
    fileprivate var withoutLocation: CGImageMetadata? {
        let tags = CGImageMetadataCopyTags(self) as? [CGImageMetadataTag] ?? []
        let names = tags.filter { tag in CGImageMetadataTagCopyPrefix(tag) as String? == kCGImageMetadataPrefixExif as String }.compactMap { tag in CGImageMetadataTagCopyName(tag) as String? }
        return CGImageMetadataCreateMutableCopy(self).map { copy in
            names.filter { name in name.hasPrefix("GPS") }.forEach { name in _ = CGImageMetadataRemoveTagWithPath(copy, nil, "\(kCGImageMetadataPrefixExif):\(name)" as CFString) }
            return copy
        }
    }
}

extension CGImageDestination {
    fileprivate func write(
        _ image: CGImage, as encoding: ImageEncoding, into type: UTType, metadata: CGImageMetadata?, auxiliaryImages own: [AuxiliaryImageKind: AuxiliaryImage],
        orientation: CGImagePropertyOrientation?, context: CIContext? = nil, reopen: () -> CGImageSource?
    ) throws(RenderingError) {
        let stated = encoding.auxiliaryImages
        let hasGainMap = !AuxiliaryImageKind.gainMaps.isDisjoint(with: stated.keys)
        let range: ImageEncoding.Range =
            switch (encoding.range, hasGainMap) {
            case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .unmet(.gainRange)
            case (.preserve, false) where type.holdsAuxiliaryImages && image.contentHeadroom > 1: .isoGainMap(base: CGColorSpace(name: CGColorSpace.displayP3))
            case (let range, _): range
            }
        let original = CGSize(width: image.width, height: image.height)
        let (width, height) = try original.fittedPixels(longestSide: encoding.longestSide ?? max(image.width, image.height))
        let adjustedMetadata = metadata.flatMap(CGImageMetadataCreateMutableCopy).map { metadata in
            switch orientation {
            case let value?: _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, NSNumber(value: value.rawValue))
            case nil: ()
            }
            _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, NSNumber(value: width))
            _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, NSNumber(value: height))
            let tiff = kCGImageMetadataPrefixTIFF as String
            [("\(tiff):ImageWidth", width), ("\(tiff):ImageLength", height)].forEach { path, value in
                let path = path as CFString
                switch CGImageMetadataCopyTagWithPath(metadata, nil, path) {
                case .some: _ = CGImageMetadataSetValueWithPath(metadata, nil, path, NSNumber(value: value))
                case nil: ()
                }
            }
            return metadata
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(encoding.quality, 0), 1), kCGImageDestinationOptimizeColorForSharing: encoding.convertsForOlderDevices]
        properties[kCGImageDestinationEncodeRequest] = range.request
        properties[kCGImageDestinationEmbedThumbnail] = encoding.embedsThumbnail ? true : nil
        properties[kCGImageDestinationBackgroundColor] = encoding.background
        properties[kCGImagePropertyOrientation] = adjustedMetadata == nil ? nil : orientation?.rawValue
        switch range {
        case .isoGainMap(let base, _) where type.holdsAuxiliaryImages && image.contentHeadroom > 1:
            let resized = width != image.width || height != image.height
            let source = CIImage(cgImage: image)
            let layout = BitmapLayout(holding: source)
            let renderer = context ?? ImagingContextCache.displayP3(for: layout)
            let scene = try resized ? source.fitted(longestSide: max(width, height)).image : source
            let contract = PixelContract(prefersDisplayP3: image.colorSpace?.isWideGamutRGB ?? true, isDeep: layout.depth == .float)
            let mapped = try contract.mapHighlights(scene, using: .compress(sourceHeadroom: image.contentHeadroom))
            let standard = renderer.createCGImage(mapped, from: scene.extent, format: contract.ciFormat(for: .drawable), colorSpace: base ?? contract.drawableColorSpace.cgColorSpace, deferred: false)
            let alternate =
                resized
                ? renderer.createCGImage(
                    scene, from: scene.extent, format: contract.ciFormat(for: .working), colorSpace: image.colorSpace.flatMap(CGColorSpaceCreateExtendedLinearized), deferred: false,
                    calculateHDRStats: true) : image
            switch (standard, alternate) {
            case (let standard?, let alternate?):
                var options = range.options ?? [:]
                options[kCGImageDestinationEncodeGenerateGainMapWithBaseImage] = true
                options[kCGImageDestinationEncodeBaseColorSpace] = standard.colorSpace?.name
                options[kCGImageDestinationEncodeAlternateColorSpace] = alternate.colorSpace?.name
                [(standard, true), (alternate, false)].forEach { rendition, isBase in
                    options[kCGImageDestinationEncodeIsBaseImage] = isBase
                    properties[kCGImageDestinationEncodeRequestOptions] = options
                    CGImageDestinationAddImageAndMetadata(self, rendition, adjustedMetadata, properties as CFDictionary)
                }
            default: throw .renderFailed(nil)
            }
        default:
            properties[kCGImageDestinationEncodeRequestOptions] = range.options
            properties[kCGImageDestinationImageMaxPixelSize] = encoding.longestSide
            CGImageDestinationAddImageAndMetadata(self, image, adjustedMetadata, properties as CFDictionary)
        }
        own.merging(stated) { _, stated in stated }.sorted { left, right in (left.key.identifier as String) < (right.key.identifier as String) }.forEach { kind, image in
            CGImageDestinationAddAuxiliaryDataInfo(self, kind.identifier, image.info)
        }
        try finish()
        switch stated.isEmpty ? nil : reopen() {
        case let source?:
            let index = CGImageSourceGetPrimaryImageIndex(source)
            switch stated.keys.first(where: { kind in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier) == nil }) {
            case let kind?: throw .refused(RenderingError.Refusal(.unfit, stating: "The format holds no \(kind.identifier)"))
            case nil: ()
            }
        case nil where stated.isEmpty: ()
        case nil: throw .unwritten(nil)
        }
    }

    func finish() throws(RenderingError) {
        switch CGImageDestinationFinalize(self) {
        case true: ()
        case false: throw .unwritten(nil)
        }
    }
}
