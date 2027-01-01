internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Encoding
internal import Files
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

        var traits: (request: CFString?, base: CGColorSpace?, subsampling: Int?, isStandard: Bool, requiresFloat: Bool) {
            switch self {
            case .preserve: (nil, nil, nil, false, false)
            case .sdr: (kCGImageDestinationEncodeToSDR, nil, nil, true, false)
            case .isoHDR: (kCGImageDestinationEncodeToISOHDR, nil, nil, false, true)
            case .isoGainMap(let base, let subsampling): (kCGImageDestinationEncodeToISOGainmap, base, subsampling, false, true)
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
            case .preserve(false): own?.withoutLocation
            case .remove: nil
            case .tags(let xmp): try RenderingError.require(CGImageMetadataCreateFromXMPData(xmp as CFData), or: .refused(.init(.malformed, at: "metadata", stating: "This data is no XMP packet")))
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

    func type(of url: URL) -> UTType { type ?? UTType(filenameExtension: url.pathExtension) ?? .png }

    func rendered(into type: UTType, extended: Bool, opaque: Bool) throws(RenderingError) -> (range: Range, standard: BitmapLayout?) {
        try RenderingError.require(quality.isFinite, .parameters)
        let hasGainMap = !AuxiliaryImageKind.gainMaps.isDisjoint(with: auxiliaryImages.keys)
        let isPaired = type.holdsAuxiliaryImages && extended
        return switch (range, hasGainMap) {
        case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .unmet(.gainRange)
        case (.preserve, false) where isPaired: (.isoGainMap(base: CGColorSpace(name: CGColorSpace.displayP3)), BitmapLayout(.byte, isOpaque: opaque))
        case (.isoGainMap, false) where !type.holdsAuxiliaryImages: throw .refused(.init(.unfit, stating: "The format holds no \(AuxiliaryImageKind.isoGainMap.identifier)"))
        case (.isoGainMap(let base, _), false) where isPaired: (range, BitmapLayout(.byte, isGray: base?.model == .monochrome, isOpaque: opaque))
        default: (range, nil)
        }
    }
}

private struct Rendition: Sendable {
    let image: CIImage
    let layout: BitmapLayout
    let space: CGColorSpace

    @Sendable func configure(_ destination: CIRenderDestination) { destination.store(in: space, alpha: layout.isOpaque ? .none : .premultiplied) }

    func bitmap(by context: CIContext) throws(RenderingError) -> CGImage {
        let drawn = context.createCGImage(image, from: image.extent, format: layout.ciFormat, colorSpace: space, deferred: false, calculateHDRStats: layout.isFloating)
        return try RenderingError.require(drawn, or: .renderFailed(nil))
    }

    func bitmap(by context: CIContext, stagedIn folder: URL, atMost stripBytes: Int, holding held: Reservation) async throws(RenderingError) -> CGImage {
        let (extent, width, height) = try image.extent.finitePixelExtent()
        let most = min(height, max(1, stripBytes / (width * layout.bytesPerPixel)))
        let rows = try context.rows(upTo: most, of: image, format: layout.ciFormat, within: held.budget, configure: configure)
        let staged = folder.appending(path: UUID().uuidString)
        defer { _ = Result { try FileManager.default.removeItem(at: staged) } }
        let file = try RenderingError.bridging(as: RenderingError.unwritten) {
            try Data().write(to: staged, options: .withoutOverwriting)
            return try FileHandle(forWritingTo: staged)
        }
        defer { try? file.close() }
        try await stride(from: 0, to: height, by: rows).async.forEach { top async throws(RenderingError) in
            try RenderingError.checkCancellation()
            let count = min(rows, height - top)
            let strip = CGRect(x: extent.minX, y: extent.maxY - CGFloat(top + count), width: extent.width, height: CGFloat(count))
            let samples = try await context.samples(UInt8.self, perPixel: layout.bytesPerPixel, of: image, in: strip, format: layout.ciFormat, within: held.budget, holding: held, configure: configure)
            try RenderingError.bridging(as: RenderingError.unwritten) { try file.write(contentsOf: samples) }
        }
        let pixels = try RenderingError.bridging(as: RenderingError.unwritten) { try Data(contentsOf: staged, options: .alwaysMapped) }
        let bitmap = try RenderingError.require(layout.image(of: pixels, width: width, height: height, in: space), or: .unwritten(nil))
        return layout.isFloating ? bitmap.copyWithCalculatedHDRStats() ?? bitmap : bitmap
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

extension UTType { var holdsAuxiliaryImages: Bool { [UTType.jpeg, .heic, .heif].contains(self) } }

// --- [ENCODING]

extension PixelBudget {
    func strip(width: Int, height: Int, layout: BitmapLayout, base: BitmapLayout?, maximum: Int?) throws(RenderingError) -> (row: Int, bytes: Int) {
        let maximum = maximum ?? 4_194_304
        try RenderingError.require(maximum > 0, .parameters)
        let row = try admit(width: width, height: 1, bytesPerPixel: max(layout.bytesPerPixel, base?.bytesPerPixel ?? 0))
        return (row, row * min(height, max(1, min(maximum, bytes) / row)))
    }
}

extension RasterRevision {
    @concurrent public func export(
        to url: URL, as encoding: ImageEncoding = ImageEncoding(), region topLeftRegion: CGRect? = nil, layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil, context: CIContext? = nil,
        maximumStripBytes: Int? = nil, within disk: PixelBudget? = nil, memory: PixelBudget = .memory
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let type = encoding.type(of: url)
        try requireDestination(url, as: type, count: 1)
        let extent = try bounds.selecting(topLeftRegion).finitePixelExtent().integral
        let traits = encoding.range.traits
        let (layout, space) = try stored(as: layout ?? (traits.requiresFloat ? self.layout.covering(.edr(headroom: 1)) : nil), in: colorSpace, over: encoding.background)
        try RenderingError.require(!traits.requiresFloat || layout.isFloating, .parameters)
        let (fitted, width, height) = try rendered(in: extent).fitted(longestSide: encoding.longestSide ?? .max)
        let folder = FileManager.default.temporaryDirectory
        let budget: PixelBudget =
            switch disk {
            case let disk?: disk
            case nil: try PixelBudget(ofVolumeHolding: folder)
            }
        let bytes = try budget.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
        let tags = try encoding.metadata.resolved(from: metadata)
        let renderer = context ?? ImageResources.bitmapContext(for: layout)
        let isUncovered = layout.isOpaque && !self.layout.isOpaque
        let covered = (isUncovered ? encoding.background : nil).map { color in fitted.composited(over: CIImage(color: CIColor(cgColor: color)).cropped(to: fitted.extent)) } ?? fitted
        let scene = try await measured(covered, compressing: traits.isStandard || !layout.holdsHighlights(in: space), by: renderer)
        let (range, baseLayout) = try encoding.rendered(into: type, extended: scene.contentHeadroom > 1, opaque: layout.isOpaque)
        let standard = try baseLayout.map { layout throws(RenderingError) in try self.standard(of: scene, headroom: scene.contentHeadroom, layout: layout, in: range.traits.base) }
        let more = try standard.map { base throws(RenderingError) in try budget.admit(width: width, height: height, bytesPerPixel: base.layout.bytesPerPixel) } ?? 0
        let own = encoding.keepsAuxiliaryImages && type.holdsAuxiliaryImages && extent == bounds ? auxiliaryImages : [:]
        let strip = try memory.strip(width: width, height: height, layout: layout, base: baseLayout, maximum: maximumStripBytes).bytes
        let shared = budget === memory
        let staging = try await budget.reserve(Int128(bytes) + Int128(more) + Int128(shared ? strip : 0))
        defer { extendLifetime(staging) }
        let grant = try await memory.reserve(strip, unless: shared ? staging : nil)
        let base: CGImage? =
            switch standard {
            case let standard?: try await standard.bitmap(by: renderer, stagedIn: folder, atMost: strip, holding: grant)
            case nil: nil
            }
        let image = try await Rendition(image: scene, layout: layout, space: space).bitmap(by: renderer, stagedIn: folder, atMost: strip, holding: grant)
        try await withImageDestination(to: url, as: type, count: 1) { destination, file throws(RenderingError) in
            try destination.write(image, over: base, as: encoding, range: range, tags: tags, auxiliaryImages: own, orientation: .up) { CGImageSourceCreateWithURL(file as CFURL, nil) }
        }
    }

    fileprivate func standard(of scene: CIImage, headroom: Float, layout: BitmapLayout, in base: CGColorSpace?) throws(RenderingError) -> Rendition {
        let contract = PixelContract(prefersDisplayP3: colorSpace?.isWideGamutRGB ?? true)
        let image = try contract.mapHighlights(scene, using: .compress(sourceHeadroom: headroom))
        return Rendition(image: image, layout: layout, space: base ?? contract.drawableColorSpace.cgColorSpace ?? layout.colorSpace)
    }
}

extension CGImage {
    public func encoded(as encoding: ImageEncoding = ImageEncoding()) throws(RenderingError) -> Data {
        let (type, encoded) = (encoding.type ?? .png, NSMutableData())
        let created = supportedImageTypes.contains(type.identifier) ? CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) : nil
        let destination = try RenderingError.require(created, or: .unwritten(nil))
        let tags = try encoding.metadata.resolved(from: nil)
        let (range, baseLayout) = try encoding.rendered(into: type, extended: contentHeadroom > 1, opaque: BitmapLayout(holding: self).isOpaque)
        let (image, base, longestSide) =
            try baseLayout.map { layout throws(RenderingError) in try paired(longestSide: encoding.longestSide, layout: layout, in: range.traits.base) } ?? (self, nil, encoding.longestSide)
        try destination.write(image, over: base, as: encoding, range: range, tags: tags, longestSide: longestSide) { CGImageSourceCreateWithData(encoded as Data as CFData, nil) }
        return encoded as Data
    }

    private func paired(longestSide: Int?, layout baseLayout: BitmapLayout, in base: CGColorSpace?) throws(RenderingError) -> (image: CGImage, base: CGImage?, longestSide: Int?) {
        let revision = RasterRevision(self)
        let context = ImageResources.bitmapContext(for: revision.layout)
        let (scene, width, height) = try revision.image().fitted(longestSide: longestSide ?? .max)
        let standard = try revision.standard(of: scene, headroom: contentHeadroom, layout: baseLayout, in: base).bitmap(by: context)
        let (layout, space) = try revision.stored(as: revision.layout.covering(.edr(headroom: 1)), in: nil)
        return (width == self.width && height == self.height ? self : try Rendition(image: scene, layout: layout, space: space).bitmap(by: context), standard, nil)
    }
}

// --- [FILES]

package func deliver(to folder: URL, _ write: (URL) async throws(RenderingError) -> [String]) async throws(RenderingError) -> [URL] {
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
    try await OperationQueue.reading.run { () throws(RenderingError) in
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
    try RenderingError.require(supportedImageTypes.contains(type.identifier), .unsupported, stating: "\(url.lastPathComponent): \(type.identifier) is no format pictures are written in")
}

// --- [IMAGE_DESTINATIONS]

extension CGImageMetadata {
    fileprivate var withoutLocation: CGImageMetadata? {
        let tags = CGImageMetadataCopyTags(self) as? [CGImageMetadataTag] ?? []
        let names = tags.filter { tag in CGImageMetadataTagCopyPrefix(tag) as String? == kCGImageMetadataPrefixExif as String }.compactMap { tag in CGImageMetadataTagCopyName(tag) as String? }
        return CGImageMetadataCreateMutableCopy(self).map { copy in
            names.filter { name in name.hasPrefix("GPS") }.forEach { name in CGImageMetadataRemoveTagWithPath(copy, nil, "\(kCGImageMetadataPrefixExif):\(name)" as CFString) }
            return copy
        }
    }

    fileprivate func stating(width: Int, height: Int, orientation: CGImagePropertyOrientation?) -> CGImageMetadata? {
        CGImageMetadataCreateMutableCopy(self).map { copy in
            let turned = orientation.map { value in [(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, Int(value.rawValue))] } ?? []
            let sizes = [(kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, width), (kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, height)]
            (turned + sizes).forEach { group, property, value in CGImageMetadataSetValueMatchingImageProperty(copy, group, property, value as NSNumber) }
            [("ImageWidth", width), ("ImageLength", height)].lazy.map { name, value in ("\(kCGImageMetadataPrefixTIFF):\(name)" as CFString, value) }.filter { path, _ in
                CGImageMetadataCopyTagWithPath(copy, nil, path) != nil
            }.forEach { path, value in CGImageMetadataSetValueWithPath(copy, nil, path, value as NSNumber) }
            return copy
        }
    }
}

extension CGImageDestination {
    func finish() throws(RenderingError) { try RenderingError.require(CGImageDestinationFinalize(self), .unwritten(nil)) }

    fileprivate func write(
        _ image: CGImage, over base: CGImage?, as encoding: ImageEncoding, range: ImageEncoding.Range, tags: CGImageMetadata?, auxiliaryImages own: [AuxiliaryImageKind: AuxiliaryImage] = [:],
        longestSide: Int? = nil, orientation: CGImagePropertyOrientation? = nil, reopen: () -> CGImageSource?
    ) throws(RenderingError) {
        let (width, height) = try CGSize(width: image.width, height: image.height).fittedPixels(longestSide: longestSide ?? .max)
        let metadata = tags?.stating(width: width, height: height, orientation: orientation)
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(encoding.quality, 0), 1), kCGImageDestinationOptimizeColorForSharing: encoding.convertsForOlderDevices]
        let (request, space, subsampling, _, _) = range.traits
        try RenderingError.require(space == nil || space?.name != nil, .unfit, at: "range", stating: "The encoder takes a base color space by name, and this one has none")
        try RenderingError.require(subsampling ?? 1 > 0, .outside(1...Double(Int32.max)), at: "range", stating: "A gain map holds one texel for 1 or more pixels a side")
        properties[kCGImageDestinationEncodeRequest] = request
        properties[kCGImageDestinationEmbedThumbnail] = encoding.embedsThumbnail ? true : nil
        properties[kCGImageDestinationBackgroundColor] = encoding.background
        properties[kCGImagePropertyOrientation] = orientation?.rawValue
        properties[kCGImageDestinationImageMaxPixelSize] = longestSide
        var options: [CFString: Any] = [:]
        options[kCGImageDestinationEncodeGainMapSubsampleFactor] = subsampling
        options[kCGImageDestinationEncodeGenerateGainMapWithBaseImage] = base == nil ? nil : true
        options[kCGImageDestinationEncodeAlternateColorSpace] = base == nil ? nil : image.colorSpace?.name
        options[kCGImageDestinationEncodeBaseColorSpace] = (base?.colorSpace ?? space)?.name
        let renditions: [(image: CGImage, isBase: Bool?)] = base.map { base in [(base, true), (image, false)] } ?? [(image, nil)]
        renditions.forEach { rendition, isBase in
            options[kCGImageDestinationEncodeIsBaseImage] = isBase
            properties[kCGImageDestinationEncodeRequestOptions] = options.isEmpty ? nil : options
            CGImageDestinationAddImageAndMetadata(self, rendition, metadata, properties as CFDictionary)
        }
        own.merging(encoding.auxiliaryImages) { _, stated in stated }.sorted { left, right in (left.key.identifier as String) < (right.key.identifier as String) }.forEach { kind, image in
            CGImageDestinationAddAuxiliaryDataInfo(self, kind.identifier, image.info)
        }
        try finish()
        let required = Array(encoding.auxiliaryImages.keys) + (base == nil ? [] : [AuxiliaryImageKind.isoGainMap])
        let written = try required.isEmpty ? nil : RenderingError.require(reopen(), or: .unwritten(nil))
        let dropped = written.flatMap { source in
            let index = CGImageSourceGetPrimaryImageIndex(source)
            return required.first { kind in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier) == nil }
        }
        try dropped.map { kind in RenderingError.refused(.init(.unfit, stating: "The format holds no \(kind.identifier)")) }?.raise()
    }
}
