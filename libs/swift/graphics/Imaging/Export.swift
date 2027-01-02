internal import Concurrency
public import CoreGraphics
public import CoreImage
internal import Encoding
internal import Files
public import Foundation
public import ImageIO
internal import MemberwiseInit
public import Rendering
internal import System
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageEncoding: Sendable {
    public enum Range: Sendable {
        case preserve
        case sdr
        case isoHDR
        case isoGainMap(base: CGColorSpace? = nil, subsampling: Int? = nil)

        var traits: (request: CFString?, isStandard: Bool, requiresFloat: Bool, gainMap: (base: CGColorSpace?, subsampling: Int?)?) {
            switch self {
            case .preserve: (nil, false, false, nil)
            case .sdr: (kCGImageDestinationEncodeToSDR, true, false, nil)
            case .isoHDR: (kCGImageDestinationEncodeToISOHDR, false, true, nil)
            case .isoGainMap(let space, let factor): (kCGImageDestinationEncodeToISOGainmap, false, true, (space, factor))
            }
        }
    }

    public enum Metadata: Sendable {
        case preserve(location: Bool = true)
        case remove
        case tags(xmp: Data)

        public static func replace(_ metadata: CGImageMetadata) throws(RenderingError) -> Self {
            let packet = CGImageMetadataCreateXMPData(metadata, nil) as Data?
            return .tags(xmp: try RenderingError.require(packet, or: .refused(.init(.unfit, at: "metadata", stating: "These tags make no XMP packet"))))
        }

        fileprivate func resolved(from own: CGImageMetadata?) throws(RenderingError) -> CGImageMetadata? {
            switch self {
            case .preserve(true): own
            case .preserve(false): try own?.withoutLocation
            case .remove: nil
            case .tags(let xmp): try RenderingError.require(CGImageMetadataCreateFromXMPData(xmp as CFData), or: .refused(.init(.malformed, at: "metadata", stating: "This data is no XMP packet")))
            }
        }

        fileprivate var removesLocation: Bool {
            switch self {
            case .preserve(false), .remove: true
            case .preserve(true), .tags: false
            }
        }
    }

    public static let writableTypes = Set<UTType>(imageTypes: CGImageDestinationCopyTypeIdentifiers())

    public var type: UTType? = nil
    public var quality: Double = 0.92
    public var range: Range = .preserve
    public var gainMapBaseIsSDR: Bool = true
    public var longestSide: Int? = nil
    public var background: CGColor? = nil
    public var metadata: Metadata = .preserve()
    public var convertsForOlderDevices: Bool = false
    public var embedsThumbnail: Bool = false
    public var keepsAuxiliaryImages: Bool = true
    public var auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:]

    var hdrBase: CGColorSpace? { gainMapBaseIsSDR ? nil : range.traits.gainMap?.base }

    func type(of url: URL) throws(RenderingError) -> UTType {
        let format =
            type ?? UTType.types(tag: url.pathExtension, tagClass: .filenameExtension, conformingTo: .image).first(where: Self.writableTypes.contains) ?? UTType(filenameExtension: url.pathExtension)
            ?? .png
        try requireDestination(url, as: format, count: 1)
        return format
    }

    func rendered(into type: UTType, extended: Bool, opaque: Bool, keeping own: [AuxiliaryImageKind: AuxiliaryImage] = [:]) throws(RenderingError) -> (range: Range, standard: BitmapLayout?) {
        try RenderingError.require(quality.isFinite, .parameters)
        let supportsCompanions = type.holdsAuxiliaryImages
        let hasGainMap = AuxiliaryImageKind.gainMaps.contains { kind in auxiliaryImages[kind] != nil || own[kind] != nil }
        let request: Range =
            switch (range, hasGainMap) {
            case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .unmet(.gainRange)
            case (.preserve, false) where supportsCompanions && extended: .isoGainMap(base: gainMapBaseIsSDR ? CGColorSpace(name: CGColorSpace.displayP3) : nil)
            default: range
            }
        switch (supportsCompanions, auxiliaryImages.keys.first ?? own.keys.first, request.traits.gainMap) {
        case (false, let kind?, _): throw .refused(.init(.unfit, stating: "The format holds no \(kind.identifier)"))
        case (_, _, nil): return (request, nil)
        case (_, _, let options?):
            let space = options.base
            try RenderingError.require(supportsCompanions, .unfit, stating: "The format holds no \(AuxiliaryImageKind.isoGainMap.identifier)")
            try RenderingError.require(space == nil || space?.name != nil, .unfit, at: "range", stating: "The encoder takes a base color space by name, and this one has none")
            try RenderingError.require(
                space.map { $0.supportsOutput && ($0.model == .rgb || $0.model == .monochrome) } ?? true, .unsupported, at: "range", stating: "The base image requires a gray or RGB output color space"
            )
            try RenderingError.require(
                (1...Int(Int32.max)).contains(options.subsampling ?? 1), .outside(1...Double(Int32.max)), at: "range", stating: "A gain map holds one texel for 1 or more pixels a side")
            let gray = gainMapBaseIsSDR && space?.model == .monochrome
            return (request, extended ? BitmapLayout(.byte, isGray: gray, isOpaque: opaque) : nil)
        }
    }
}

private struct Rendition: Sendable {
    let image: CIImage
    let layout: BitmapLayout
    let space: CGColorSpace

    func bitmap(by context: CIContext) throws(RenderingError) -> CGImage {
        let drawn = context.createCGImage(image, from: image.extent, format: layout.ciFormat, colorSpace: space, deferred: false, calculateHDRStats: layout.isFloating)
        return try RenderingError.require(drawn, or: .renderFailed(nil))
    }

    func bitmap(by context: CIContext, stagedIn folder: URL, using strip: BitmapStrip) async throws(RenderingError) -> CGImage {
        let (_, width, height) = try image.extent.finitePixelExtent()
        let staged = folder.appending(path: UUID().uuidString)
        let file = try RenderingError.bridging(as: RenderingError.unwritten) {
            let output = try FileDescriptor.open(staged.localPath, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: .ownerReadWrite)
            return OwnedFileDescriptor(output)
        }
        try await strip.write(image, layout: layout, space: space, by: context, to: file.descriptor)
        do throws(Errno) { try file.close() } catch { throw .unwritten(error as NSError) }
        let pixels = try RenderingError.bridging(as: RenderingError.unwritten) {
            let mapped = try Data(contentsOf: staged, options: .alwaysMapped)
            try FileManager.default.removeItem(at: staged)
            return mapped
        }
        let bitmap = try RenderingError.require(layout.image(of: pixels, width: width, height: height, in: space), or: .unwritten(nil))
        let (headroom, average) = (image.contentHeadroom, image.contentAverageLightLevel)
        let known = layout.isFloating && headroom.isFinite && headroom >= 1 && average.isFinite && average > 0
        let measured = known ? CGImageCreateCopyWithContentHeadroom(headroom, bitmap)?.copy(contentAverageLightLevel: average) : nil
        return layout.isFloating ? measured ?? bitmap.copyWithCalculatedHDRStats() ?? bitmap : bitmap
    }
}

final class StagingFolder: Sendable {
    let url: URL

    init(beside folder: URL = FileManager.default.temporaryDirectory) throws(RenderingError) {
        url = try RenderingError.bridging(as: RenderingError.unwritten) { try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true) }
    }

    deinit { _ = Result { try FileManager.default.removeItem(at: url) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set where Element == UTType { init(imageTypes identifiers: CFArray?) { self.init((identifiers as? [String] ?? []).compactMap { UTType(identifier: $0, allowUndeclared: true) }) } }

extension UTType {
    private static let heifFamily = heif.supertypes.filter { $0.isSubtype(of: .image) }
    var isHEIF: Bool { Self.heifFamily.contains(where: conforms(to:)) }
    var holdsAuxiliaryImages: Bool { ImageEncoding.writableTypes.contains(self) && (self == .jpeg || self == .dng || isHEIF) }
}

// --- [ENCODING]

extension PixelBudget {
    func strip(width: Int, height: Int, layout: BitmapLayout, base: BitmapLayout?, maximum: Int?, available: Int? = nil) throws(RenderingError) -> (row: Int, bytes: Int) {
        let row = try admit(width: width, height: 1, bytesPerPixel: max(layout.bytesPerPixel, base?.bytesPerPixel ?? 0))
        let maximum = maximum ?? (4 << 20)
        try RenderingError.require(maximum > 0, .parameters)
        let room = available ?? bytes
        try RenderingError.require(row <= room, .capacity(row, limit: max(0, room)))
        return (row, row * min(height, max(1, min(maximum, room) / row)))
    }
}

extension RasterRevision {
    @concurrent public func export(
        to url: URL, as encoding: ImageEncoding = ImageEncoding(), region topLeftRegion: CGRect? = nil, layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil, context: CIContext? = nil,
        maximumStripBytes: Int? = nil, within disk: PixelBudget? = nil, memory: PixelBudget = .memory
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let type = try encoding.type(of: url)
        try await writeFile(at: url) { staged async throws(RenderingError) in
            let budget =
                switch disk {
                case let disk?: disk
                case nil: try PixelBudget(ofVolumeHolding: staged.deletingLastPathComponent())
                }
            try await write(
                to: staged, as: type, encoding: encoding, region: topLeftRegion, layout: layout, colorSpace: colorSpace, context: context, maximumStripBytes: maximumStripBytes, disk: budget,
                memory: memory, available: memory.bytes)
        }
    }

    func write(
        to url: URL, as type: UTType, encoding: ImageEncoding, region topLeftRegion: CGRect? = nil, layout: BitmapLayout?, colorSpace: CGColorSpace?, context: CIContext?, maximumStripBytes: Int?,
        disk budget: PixelBudget, memory: PixelBudget, available: Int
    ) async throws(RenderingError) {
        let extent = try bounds.selecting(topLeftRegion).finitePixelExtent().integral
        let traits = encoding.range.traits
        let (layout, space) = try stored(as: layout, in: encoding.hdrBase ?? colorSpace, over: encoding.background, requiresFloat: traits.requiresFloat)
        let (fitted, width, height) = try rendered(in: extent).fitted(longestSide: encoding.longestSide ?? .max)
        let folder = url.deletingLastPathComponent()
        let bytes = try budget.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
        let tags = try encoding.metadata.resolved(from: metadata)
        let renderer = context ?? ImageResources.bitmapContext(for: layout)
        let isUncovered = layout.isOpaque && !self.layout.isOpaque
        let covered = (isUncovered ? encoding.background : nil).map { color in fitted.composited(over: CIImage(color: CIColor(cgColor: color)).cropped(to: fitted.extent)) } ?? fitted
        let scene = try await measured(covered, compressing: traits.isStandard || !layout.holdsHighlights(in: space), by: renderer)
        let own = encoding.keepsAuxiliaryImages && extent == bounds ? auxiliaryImages : [:]
        let (range, baseLayout) = try encoding.rendered(into: type, extended: scene.contentHeadroom > 1, opaque: layout.isOpaque, keeping: own)
        let standard = try baseLayout.map { layout throws(RenderingError) in
            try self.standard(of: scene, headroom: scene.contentHeadroom, layout: layout, in: encoding.gainMapBaseIsSDR ? range.traits.gainMap?.base : nil)
        }
        let more = try standard.map { base throws(RenderingError) in try budget.admit(width: width, height: height, bytesPerPixel: base.layout.bytesPerPixel) } ?? 0
        let staged = Int128(bytes) + Int128(more)
        let room = available - (budget === memory ? Int(clamping: staged) : 0)
        let capacity = try memory.strip(width: width, height: height, layout: layout, base: baseLayout, maximum: maximumStripBytes, available: room).bytes
        let strip = try await BitmapStrip(bytes: capacity, available: room, within: memory, staging: staged, on: budget)
        defer { extendLifetime(strip) }
        let base: CGImage? =
            switch standard {
            case let standard?: try await standard.bitmap(by: renderer, stagedIn: folder, using: strip)
            case nil: nil
            }
        let image = try await Rendition(image: scene, layout: layout, space: space).bitmap(by: renderer, stagedIn: folder, using: strip)
        try RenderingError.checkCancellation()
        let destination = try RenderingError.require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil), or: .unwritten(nil))
        try destination.write(image, over: base, as: encoding, range: range, tags: tags, auxiliaryImages: own, orientation: .up) { CGImageSourceCreateWithURL(url as CFURL, nil) }
    }

    fileprivate func standard(of scene: CIImage, headroom: Float, layout: BitmapLayout, in base: CGColorSpace?) throws(RenderingError) -> Rendition {
        let contract = PixelContract(prefersDisplayP3: colorSpace?.isWideGamutRGB ?? true)
        let image = try contract.mapHighlights(scene, using: .compress(sourceHeadroom: headroom))
        return Rendition(image: image, layout: layout, space: base ?? contract.drawableColorSpace.cgColorSpace ?? layout.colorSpace)
    }
}

extension CGImage {
    public func encoded(as encoding: ImageEncoding = ImageEncoding()) throws(RenderingError) -> Data {
        let type = encoding.type ?? .png
        let encoded = try RenderingError.require(CFDataCreateMutable(nil, 0), or: .unwritten(nil))
        let created = ImageEncoding.writableTypes.contains(type) ? CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) : nil
        let destination = try RenderingError.require(created, or: .unwritten(nil))
        let tags = try encoding.metadata.resolved(from: nil)
        let (range, baseLayout) = try encoding.rendered(into: type, extended: contentHeadroom > 1, opaque: BitmapLayout(holding: self).isOpaque)
        let (image, base, longestSide) =
            try baseLayout.map { layout throws(RenderingError) in try paired(as: encoding, layout: layout, in: range.traits.gainMap?.base) } ?? (self, nil, encoding.longestSide)
        try destination.write(image, over: base, as: encoding, range: range, tags: tags, longestSide: longestSide) { CGImageSourceCreateWithData(encoded, nil) }
        return encoded as Data
    }

    private func paired(as encoding: ImageEncoding, layout baseLayout: BitmapLayout, in base: CGColorSpace?) throws(RenderingError) -> (image: CGImage, base: CGImage?, longestSide: Int?) {
        let revision = RasterRevision(self)
        let context = ImageResources.bitmapContext(for: revision.layout)
        let (scene, width, height) = try revision.image().fitted(longestSide: encoding.longestSide ?? .max)
        let standard = try revision.standard(of: scene, headroom: contentHeadroom, layout: baseLayout, in: encoding.gainMapBaseIsSDR ? base : nil).bitmap(by: context)
        let hdrSpace = encoding.hdrBase
        let (layout, space) = try revision.stored(as: nil, in: hdrSpace, requiresFloat: true)
        let unchanged = width == self.width && height == self.height && (hdrSpace == nil || hdrSpace == colorSpace)
        return (unchanged ? self : try Rendition(image: scene, layout: layout, space: space).bitmap(by: context), standard, nil)
    }
}

// --- [FILES]

package func deliver<Names: Sequence<String>>(to folder: URL, _ write: (URL) async throws(RenderingError) -> Names) async throws(RenderingError) -> [URL] {
    try RenderingError.checkCancellation()
    let staging = try StagingFolder(beside: folder)
    defer { extendLifetime(staging) }
    let names = try await write(staging.url)
    var delivered: [URL] = []
    do throws(RenderingError) {
        try names.forEach { name throws(RenderingError) in
            let url = folder.appending(component: name)
            try publish(staging.url.appending(component: name), at: url)
            delivered.append(url)
        }
        return delivered
    } catch { throw delivered.isEmpty ? error : .partialDelivery(delivered, cause: error) }
}

func publish(_ staged: URL, at url: URL) throws(RenderingError) {
    let (source, target) = (try RenderingError.require(FilePath(staged), or: .unwritten(nil)), try RenderingError.require(FilePath(url), or: .unwritten(nil)))
    try RenderingError.checkCancellation()
    try RenderingError.bridging(as: RenderingError.unwritten) { try source.rename(to: target) }
}

func writeFile(at url: URL, _ write: (URL) async throws(RenderingError) -> Void) async throws(RenderingError) {
    _ = try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
        try await write(staging.appending(component: url.lastPathComponent))
        return [url.lastPathComponent]
    }
}

func copyFile(from source: URL, to target: URL) async throws(RenderingError) {
    try await readImage { () throws(RenderingError) in
        try [source].withSecurityScope { () throws(RenderingError) in try RenderingError.bridging(as: RenderingError.unwritten) { try FileManager.default.copyItem(at: source.canonical(), to: target) }
        }
    }
}

func withImageDestination(to url: URL, as type: UTType, count: Int, options: CFDictionary? = nil, _ write: (CGImageDestination, URL) throws(RenderingError) -> Void) async throws(RenderingError) {
    try requireDestination(url, as: type, count: count)
    try await writeFile(at: url) { file throws(RenderingError) in
        try write(RenderingError.require(CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, count, options), or: .unwritten(nil)), file)
    }
}

private func requireDestination(_ url: URL, as type: UTType, count: Int) throws(RenderingError) {
    try RenderingError.require(url.isFileURL && count > 0, .parameters)
    try RenderingError.require(ImageEncoding.writableTypes.contains(type), .unsupported, stating: "\(url.lastPathComponent): \(type.identifier) is no format pictures are written in")
}

// --- [IMAGE_DESTINATIONS]

extension CGImageMetadata {
    var withoutLocation: CGImageMetadata {
        get throws(RenderingError) {
            let namespaces: Set<CFString> = [kCGImageMetadataNamespaceExif, kCGImageMetadataNamespaceExifEX, kCGImageMetadataNamespaceExifAux, kCGImageMetadataNamespaceIPTCExtension]
            let coordinates: Set<CFString> = [
                kCGImagePropertyIPTCExtLocationGPSAltitude, kCGImagePropertyIPTCExtLocationGPSLatitude, kCGImagePropertyIPTCExtLocationGPSLongitude, kCGImagePropertyIPTCExtRatingRegionGPSAltitude,
                kCGImagePropertyIPTCExtRatingRegionGPSLatitude, kCGImagePropertyIPTCExtRatingRegionGPSLongitude
            ]
            var paths: [CFString] = []
            CGImageMetadataEnumerateTagsUsingBlock(self, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { path, tag in
                switch (CGImageMetadataTagCopyNamespace(tag), CGImageMetadataTagCopyName(tag)) {
                case (let namespace?, let name?) where namespaces.contains(namespace) && ((name as String).hasPrefix("GPS") || coordinates.contains(name)): paths.append(path)
                default: break
                }
                return true
            }
            let copy = try RenderingError.require(CGImageMetadataCreateMutableCopy(self), or: .unwritten(nil))
            try RenderingError.require(paths.reversed().allSatisfy { path in CGImageMetadataRemoveTagWithPath(copy, nil, path) }, .unwritten(nil))
            return copy
        }
    }

    fileprivate func stating(width: Int, height: Int, orientation: CGImagePropertyOrientation?) throws(RenderingError) -> CGImageMetadata {
        let copy = try RenderingError.require(CGImageMetadataCreateMutableCopy(self), or: .unwritten(nil))
        let turned = orientation.map { value in [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, Int(value.rawValue))] } ?? []
        let sizes = [(kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, width), (kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, height)]
        let updated = (turned + sizes).allSatisfy { group, property, value in CGImageMetadataSetValueMatchingImageProperty(copy, group, property, value as CFTypeRef) }
        let dimensions = [("ImageWidth", width), ("ImageLength", height)].allSatisfy { name, value in
            let path = "\(kCGImageMetadataPrefixTIFF):\(name)" as CFString
            return CGImageMetadataCopyTagWithPath(copy, nil, path) == nil || CGImageMetadataSetValueWithPath(copy, nil, path, value as CFTypeRef)
        }
        try RenderingError.require(updated && dimensions, .unwritten(nil))
        return copy
    }
}

extension CGImageDestination {
    func finish() throws(RenderingError) { try RenderingError.require(CGImageDestinationFinalize(self), .unwritten(nil)) }

    fileprivate func write(
        _ image: CGImage, over base: CGImage?, as encoding: ImageEncoding, range: ImageEncoding.Range, tags: CGImageMetadata?, auxiliaryImages own: [AuxiliaryImageKind: AuxiliaryImage] = [:],
        longestSide: Int? = nil, orientation: CGImagePropertyOrientation? = nil, reopen: () -> CGImageSource?
    ) throws(RenderingError) {
        let (width, height) = try CGSize(width: image.width, height: image.height).fittedPixels(longestSide: longestSide ?? .max)
        let metadata = try tags?.stating(width: width, height: height, orientation: orientation)
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(encoding.quality, 0), 1), kCGImageDestinationOptimizeColorForSharing: encoding.convertsForOlderDevices]
        properties[kCGImageDestinationEncodeRequest] = range.traits.request
        properties[kCGImageMetadataShouldExcludeGPS] = encoding.metadata.removesLocation ? true : nil
        properties[kCGImageDestinationEmbedThumbnail] = encoding.embedsThumbnail ? true : nil
        properties[kCGImageDestinationBackgroundColor] = encoding.background
        properties[kCGImagePropertyOrientation] = orientation?.rawValue
        properties[kCGImageDestinationImageMaxPixelSize] = longestSide
        var options: [CFString: Any] = [:]
        let gainMap = range.traits.gainMap
        let pair = base.map { standard in encoding.gainMapBaseIsSDR ? (standard, image) : (image, standard) }
        options[kCGImageDestinationEncodeBaseIsSDR] = gainMap == nil ? nil : encoding.gainMapBaseIsSDR
        options[kCGImageDestinationEncodeGainMapSubsampleFactor] = gainMap?.subsampling
        options[kCGImageDestinationEncodeGenerateGainMapWithBaseImage] = pair == nil ? nil : true
        options[kCGImageDestinationEncodeAlternateColorSpace] = pair?.1.colorSpace?.name
        options[kCGImageDestinationEncodeBaseColorSpace] = (pair?.0.colorSpace ?? gainMap?.base)?.name
        let renditions: [(image: CGImage, isBase: Bool?)] = pair.map { primary, alternate in [(primary, true), (alternate, false)] } ?? [(image, nil)]
        renditions.forEach { rendition, isBase in
            options[kCGImageDestinationEncodeIsBaseImage] = isBase
            properties[kCGImageDestinationEncodeRequestOptions] = options.isEmpty ? nil : options
            CGImageDestinationAddImageAndMetadata(self, rendition, metadata, properties as CFDictionary)
        }
        let companions = own.merging(encoding.auxiliaryImages) { _, stated in stated }.sorted { left, right in (left.key.identifier as String) < (right.key.identifier as String) }
        try companions.forEach { kind, image throws(RenderingError) in
            switch try encoding.metadata.removesLocation ? image.metadata?.withoutLocation : nil {
            case nil: CGImageDestinationAddAuxiliaryDataInfo(self, kind.identifier, image.info)
            case let metadata?:
                var info = try RenderingError.require(image.info as? [CFString: Any], or: .unwritten(nil))
                info[kCGImageAuxiliaryDataInfoMetadata] = metadata
                CGImageDestinationAddAuxiliaryDataInfo(self, kind.identifier, info as CFDictionary)
            }
        }
        try finish()
        let required = companions.map(\.key) + (gainMap == nil ? [] : [AuxiliaryImageKind.isoGainMap])
        let written = try required.isEmpty ? nil : RenderingError.require(reopen(), or: .unwritten(nil))
        let dropped = written.flatMap { source in
            let index = CGImageSourceGetPrimaryImageIndex(source)
            return required.first { kind in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier) == nil }
        }
        try dropped.map { kind in RenderingError.refused(.init(.unfit, stating: "The format holds no \(kind.identifier)")) }?.raise()
    }
}
