internal import AVFoundation
internal import Algorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
internal import Encoding
internal import Files
public import Foundation
public import ImageIO
public import Rendering
internal import SchedulingLayout
package import ShadingLayout
package import System
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageProperties: Equatable, Sendable {
    public let type: UTType?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: CGImagePropertyOrientation
    public let bitsPerComponent: Int
    public let isFloating: Bool
    public let hasAlpha: Bool
    public let isComplete: Bool
    public let colorProfileName: String?
    public let captured: Date?
    public let camera: String?
    public let lens: String?
    public let auxiliaryKinds: Set<AuxiliaryImageKind>
    public let frameIndex: Int
    public let frameCount: Int
}

private struct JPEGScan {
    private enum Position: Equatable {
        case marker
        case code
        case high(UInt8)
        case low(UInt8, high: UInt8)
        case segment(UInt8, left: Int)
        case light
        case escape
        case ended
        case broken
    }

    private var position = Position.marker
    private var hasLight = false

    var isWhole: Bool { position == .ended }
    var isFinished: Bool { position == .ended || position == .broken }

    mutating func read(_ byte: UInt8) {
        func segment(_ code: UInt8, left: Int) -> Position { left > 0 ? .segment(code, left: left) : code == 0xDA ? .light : .marker }
        position =
            switch (position, byte) {
            case (.marker, 0xFF), (.code, 0xFF): .code
            case (.code, 0x01), (.code, 0xD8), (.code, 0xD0...0xD7): .marker
            case (.code, 0xD9), (.escape, 0xD9): hasLight ? .ended : .broken
            case (.marker, _), (.code, 0x00): .broken
            case (.light, 0xFF), (.escape, 0xFF): .escape
            case (.light, _), (.escape, 0x00), (.escape, 0xD0...0xD7): .light
            case (.code, let code), (.escape, let code): .high(code)
            case (.high(let code), let high): .low(code, high: high)
            case (.low(let code, let high), let low): segment(code, left: Int(high) << 8 + Int(low) - 2)
            case (.segment(let code, let left), _): segment(code, left: left - 1)
            case (.ended, _), (.broken, _): position
            }
        hasLight = hasLight || position == .light
    }
}

public enum ImageSource: Hashable, Sendable {
    public enum Frames: Sendable {
        case primary
        case index(Int)
        case all
    }

    public enum MetadataEdit: ~Sendable {
        case tags(CGImageMetadata, merging: Bool = true)
        case capture(orientation: CGImagePropertyOrientation? = nil, date: Date? = nil)
    }

    case file(URL)
    case data(Data)
    case movie(URL, at: Duration = .zero)

    private var url: URL? {
        switch self {
        case .file(let url), .movie(let url, _): url
        case .data: nil
        }
    }

    package var fileVersion: Stat? { url.flatMap { url in [url].withSecurityScope { try? url.status()?.contentVersion } } }

    private func opened() throws(RenderingError) -> CGImageSource {
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
            case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
            case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            case .movie: nil
            }
        return try read(source.flatMap { source in CGImageSourceGetCount(source) > 0 ? source : nil })
    }

    private func frame(_ requested: Int?, of source: CGImageSource) throws(RenderingError) -> SourceFrame {
        let index = requested ?? CGImageSourceGetPrimaryImageIndex(source)
        try RenderingError.require((0..<CGImageSourceGetCount(source)).contains(index), .parameters)
        let file = (CGImageSourceCopyProperties(source, nil) as? [CFString: Any])?[kCGImagePropertyFileContentsDictionary] as? [CFString: Any]
        let images = file?[kCGImagePropertyImages] as? [[CFString: Any]] ?? []
        let places = images.enumerated().map { position, image in image[kCGImagePropertyImageIndex] as? Int ?? position }
        let contents = places.firstIndex(of: index).map { place in images[place] } ?? [:]
        return SourceFrame(source: source, index: index, properties: try read(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]), contents: contents)
    }

    private func read<Value>(_ value: Value?) throws(RenderingError) -> Value { try RenderingError.require(value, or: .unreadable(url)) }

    private var scope: [URL] { [url].compactMap(\.self) }

    private func accessing<Value>(_ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value { try scope.withSecurityScope(body) }

    private func reading<Value: Sendable>(_ index: Int?, _ body: @escaping @Sendable (SourceFrame) throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await OperationQueue.reading.run { [self] () throws(RenderingError) in try accessing { () throws(RenderingError) in try body(frame(index, of: opened())) } }
    }

    private var endsWhole: Bool {
        let length = 1 << 20
        func isWhole(after scan: JPEGScan = JPEGScan(), _ next: () -> Data?) -> Bool {
            let bytes = next() ?? Data()
            let read = bytes.reduce(into: scan) { scan, byte in scan.read(byte) }
            return bytes.isEmpty || read.isFinished ? read.isWhole : isWhole(after: read, next)
        }
        switch self {
        case .data(let data):
            var chunks = data.chunks(ofCount: length).makeIterator()
            return isWhole { chunks.next() }
        case .file(let url), .movie(let url, _):
            let file: FileHandle? = try? FileHandle(forReadingFrom: url)
            return isWhole { try? file?.read(upToCount: length) }
        }
    }

    // --- [METADATA]

    public func properties(at index: Int? = nil, assuming zone: TimeZone = .current) throws(RenderingError) -> ImageProperties {
        try accessing { () throws(RenderingError) in
            let source = try opened()
            let frame = try frame(index, of: source)
            let exif = frame.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let tiff = frame.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String
            let place: TimeZone? = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String).map(TimeZone.init(exifOffset:)) ?? zone
            let type = (CGImageSourceGetType(source) as String?).flatMap { identifier in UTType(identifier) }
            return ImageProperties(
                type: type, pixelWidth: frame.properties[kCGImagePropertyPixelWidth] as? Int ?? 0, pixelHeight: frame.properties[kCGImagePropertyPixelHeight] as? Int ?? 0,
                orientation: frame.orientation, bitsPerComponent: frame.bits, isFloating: frame.isFloating, hasAlpha: frame.properties[kCGImagePropertyHasAlpha] as? Bool ?? false,
                isComplete: CGImageSourceGetStatusAtIndex(source, frame.index) == .statusComplete && (type != .jpeg || endsWhole),
                colorProfileName: frame.properties[kCGImagePropertyProfileName] as? String,
                captured: taken.flatMap { text in place.flatMap { zone in try? Date(text, strategy: .exif(in: zone)) } },
                camera: (tiff[kCGImagePropertyTIFFModel] ?? tiff[kCGImagePropertyTIFFMake]) as? String, lens: exif[kCGImagePropertyExifLensModel] as? String, auxiliaryKinds: frame.auxiliaryKinds,
                frameIndex: frame.index, frameCount: CGImageSourceGetCount(source))
        }
    }

    public func metadata(at index: Int? = nil) throws(RenderingError) -> CGImageMetadata? {
        try accessing { () throws(RenderingError) in
            let source = try opened()
            return try CGImageSourceCopyMetadataAtIndex(source, frame(index, of: source).index, nil)
        }
    }

    public func auxiliaryImage(_ kind: AuxiliaryImageKind, at index: Int? = nil) throws(RenderingError) -> AuxiliaryImage? {
        try RenderingError.checkCancellation()
        let image = try accessing { () throws(RenderingError) in try frame(index, of: opened()).auxiliaryImage(kind) }
        try RenderingError.checkCancellation()
        return image
    }

    // --- [DECODING]

    @concurrent public func decode(
        longestSide: Int, at index: Int? = nil, in topLeftRegion: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false,
        within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.require(longestSide > 0, .parameters)
        let isWhole = topLeftRegion == nil && colorSpace == nil
        let selection = Selection(region: topLeftRegion, longestSide: longestSide, colorSpace: colorSpace)
        func shown(_ picture: RasterRevision, _ reservation: Reservation) async throws(RenderingError) -> CGImage {
            defer { extendLifetime(reservation) }
            return try await picture.preview(
                longestSide: longestSide, in: topLeftRegion, layout: picture.layout.covering(range), colorSpace: colorSpace, context: nil, within: memory, holding: reservation)
        }
        switch self {
        case .movie(let url, let time):
            let (image, reservation) = try await moment(of: url, at: time, selection, range: range, within: memory)
            return try await isWhole ? image : shown(RasterRevision(image), reservation)
        case .file, .data:
            let stored = try await stored(index)
            let direct: CGImage? =
                switch (stored.isDocument, isWhole) {
                case (true, _): try await page(stored.index, selection, range: range, within: memory).image
                case (false, true): try await thumbnail(of: stored, longestSide: longestSide, range: range, allowsEmbedded: allowsEmbedded, within: memory)
                case (false, false): nil
                }
            switch direct {
            case let image?: return image
            case nil:
                let (picture, reservation) = try await decoded(stored, selection, holds: .color, range: range, within: memory)
                return try await shown(picture, reservation)
            }
        }
    }

    @concurrent public func revision(at index: Int? = nil, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> RasterRevision {
        try await revision(at: index, holds: .color, range: range, within: memory)
    }

    @concurrent package func revision(at index: Int, holds content: field_picture_content, within memory: PixelBudget = .memory) async throws(RenderingError) -> RasterRevision {
        try await revision(at: index, holds: content, range: nil, within: memory)
    }

    private func revision(at index: Int?, holds content: field_picture_content, range: DynamicRangeMode?, within memory: PixelBudget) async throws(RenderingError) -> RasterRevision {
        let version = fileVersion
        let picture: RasterRevision
        switch self {
        case .movie(let url, let time): picture = RasterRevision(try await moment(of: url, at: time, Selection(), range: range, within: memory).image)
        case .file, .data:
            let stored = try await stored(index)
            try RenderingError.require(!stored.isDocument || content == .color, .unsupported, stating: "A page is drawn in color and holds no numbers")
            picture =
                try await stored.isDocument
                ? RasterRevision(page(stored.index, Selection(), range: range, within: memory).image) : decoded(stored, Selection(), holds: content, range: range, within: memory).picture
        }
        try RenderingError.checkCancellation()
        try RenderingError.require(version == nil || fileVersion == version, .cancelled)
        return picture
    }

    private struct Selection: Sendable {
        var region: CGRect? = nil
        var longestSide: Int? = nil
        var colorSpace: CGColorSpace? = nil
    }

    private func stored(_ index: Int?) async throws(RenderingError) -> StoredPicture {
        try await reading(index) { [self] frame throws(RenderingError) in
            StoredPicture(
                index: frame.index, width: try frame.isDocument ? 0 : read(frame.properties[kCGImagePropertyPixelWidth] as? Int),
                height: try frame.isDocument ? 0 : read(frame.properties[kCGImagePropertyPixelHeight] as? Int), orientation: frame.orientation, bits: frame.bits, isFloating: frame.isFloating,
                isGray: frame.properties[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelGray as String, isDocument: frame.isDocument, auxiliaryKinds: frame.auxiliaryKinds,
                companionBytes: frame.companionBytes, thumbnails: frame.thumbnails)
        }
    }

    private func thumbnail(
        of stored: StoredPicture, longestSide: Int, range: DynamicRangeMode?, allowsEmbedded: Bool, within memory: PixelBudget
    ) async throws(RenderingError) -> CGImage? {
        let decoding = stored.decoding(range)
        let source = (stored.width, stored.height, stored.bytesPerPixel(in: decoding))
        func load(_ sizes: [(width: Int, height: Int, bytesPerPixel: Int)], fromImage: Bool) async throws(RenderingError) -> CGImage? {
            let reservation = try await memory.reserve(memory.admit(sizes))
            let image = try await reading(stored.index) { frame in
                defer { extendLifetime(reservation) }
                var options = stored.options(decoding, holds: .color)
                options[kCGImageSourceCreateThumbnailWithTransform] = true
                options[kCGImageSourceThumbnailMaxPixelSize] = longestSide
                options[kCGImageSourceCreateThumbnailFromImageAlways] = fromImage
                return CGImageSourceCreateThumbnailAtIndex(frame.source, frame.index, options as CFDictionary)
            }
            try RenderingError.checkCancellation()
            let needed = min(longestSide, max(stored.width, stored.height))
            return image.flatMap { image in (fromImage || max(image.width, image.height) >= needed) && (!stored.combines(decoding) || image.contentHeadroom > 1) ? image : nil }
        }
        let embedded = allowsEmbedded && stored.holdsThumbnails(for: longestSide) ? stored.thumbnails.map { size in (width: size.x, height: size.y, bytesPerPixel: source.2) } : []
        let supplied = try await embedded.isEmpty ? nil : load(embedded, fromImage: false)
        return switch supplied {
        case let supplied?: supplied
        case nil: try await load([source], fromImage: true)
        }
    }

    private func decoded(
        _ stored: StoredPicture, _ selection: Selection, holds content: field_picture_content, range: DynamicRangeMode?, within memory: PixelBudget
    ) async throws(RenderingError) -> (picture: RasterRevision, reservation: Reservation) {
        struct Decoded: Sendable {
            let pixels: CGImage
            let tags: Data?
            let companions: [AuxiliaryImageKind: AuxiliaryImage]
        }
        let (bounds, decoding) = (stored.bounds, content == .color ? stored.decoding(range) : nil)
        let shown = bounds.selecting(selection.region)
        try RenderingError.require(shown.hasFinitePixels, .region)
        let output = try selection.longestSide.map { side throws(RenderingError) in
            let (width, height) = try shown.size.fittedPixels(longestSide: side)
            return try memory.admit(width: width, height: height, bytesPerPixel: stored.layout.covering(range).bytesPerPixel)
        }
        let factor = stored.combines(decoding) ? nil : selection.longestSide.flatMap { side in
            [8, 4, 2].first { factor in CGFloat(side * factor) <= max(shown.width, shown.height) && CGFloat(2 * factor) < min(shown.width, shown.height) }
        }
        func attempt(charging share: Int) async throws(RenderingError) -> (held: (Decoded, Reservation)?, needed: Int) {
            let reservation = try await memory.reserve(share + (output ?? stored.companionBytes))
            let decoded = try await reading(stored.index) { [self] frame throws(RenderingError) in
                defer { extendLifetime(reservation) }
                var options = stored.options(decoding, holds: content)
                options[kCGImageSourceSubsampleFactor] = factor
                options[kCGImageSourcePrioritizeQuality] = factor == nil
                return Decoded(
                    pixels: try read(CGImageSourceCreateImageAtIndex(frame.source, frame.index, options as CFDictionary)),
                    tags: CGImageSourceCopyMetadataAtIndex(frame.source, frame.index, nil).flatMap { metadata in CGImageMetadataCreateXMPData(metadata, nil) as Data? },
                    companions: output == nil ? frame.companions : [:])
            }
            try RenderingError.checkCancellation()
            let needed = try memory.admit(decoded.pixels)
            return (needed <= share ? (decoded, reservation) : nil, needed)
        }
        let first = try await attempt(charging: memory.admit(width: stored.width, height: stored.height, bytesPerPixel: stored.bytesPerPixel(in: decoding)))
        let held = try await first.held == nil ? attempt(charging: first.needed).held : first.held
        let (decoded, reservation) = try RenderingError.require(held, or: .unmet(.capacity(first.needed, limit: memory.bytes)))
        let picture = RasterRevision(decoded.pixels, holds: content, orientation: stored.orientation, tags: decoded.tags, auxiliaryImages: decoded.companions)
        return (picture.bounds == bounds ? picture : picture.spread(over: bounds, keeping: shown), reservation)
    }

    private func page(_ index: Int, _ selection: Selection, range: DynamicRangeMode?, within memory: PixelBudget) async throws(RenderingError) -> (image: CGImage, reservation: Reservation) {
        @Sendable func leaf() throws(RenderingError) -> (page: CGPDFPage, paper: CGRect) {
            let document: CGPDFDocument? =
                switch self {
                case .file(let url), .movie(let url, _): CGPDFDocument(url as CFURL)
                case .data(let data): CGDataProvider(data: data as CFData).flatMap { provider in CGPDFDocument(provider) }
                }
            let page = try read(document?.page(at: index + 1))
            let (box, isTurned) = (page.getBoxRect(.cropBox), !page.rotationAngle.isMultiple(of: 180))
            return (page, CGRect(x: 0, y: 0, width: isTurned ? box.height : box.width, height: isTurned ? box.width : box.height))
        }
        let paper = try await OperationQueue.reading.run { () throws(RenderingError) in try accessing { () throws(RenderingError) in try leaf().paper } }
        let area = selection.region.map { region in paper.intersection(CGRect(x: region.minX, y: paper.maxY - region.maxY, width: region.width, height: region.height)) } ?? paper
        try RenderingError.require(area.hasFinitePixels, .region)
        let (width, height) = try area.size.scaledPixels(by: selection.longestSide.map { side in CGFloat(side) / max(area.width, area.height) } ?? 1)
        let layout = BitmapLayout(.byte, isGray: selection.colorSpace?.model == .monochrome, isOpaque: true).covering(range)
        let space = selection.colorSpace.flatMap { space in layout.isFloating ? CGColorSpaceCreateExtendedLinearized(space) : CGColorSpaceCreateCopyWithStandardRange(space) }
            ?? (layout.isFloating || layout.isGray ? nil : CGColorSpace(name: CGColorSpace.sRGB)) ?? layout.colorSpace
        let reservation = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel))
        let drawn = try await OperationQueue.reading.run { () throws(RenderingError) in
            defer { extendLifetime(reservation) }
            return try accessing { () throws(RenderingError) in
                let (page, context) = (try leaf().page, try layout.context(width: width, height: height, in: space))
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.scaleBy(x: CGFloat(width) / area.width, y: CGFloat(height) / area.height)
                context.translateBy(x: -area.minX, y: -area.minY)
                context.concatenate(page.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true))
                context.drawPDFPage(page)
                return try read(context.makeImage())
            }
        }
        return (drawn, reservation)
    }

    private func moment(
        of url: URL, at time: Duration, _ selection: Selection, range: DynamicRangeMode?, within memory: PixelBudget
    ) async throws(RenderingError) -> (image: CGImage, reservation: Reservation) {
        try await [url].withSecurityScope { () async throws(RenderingError) in
            let asset = AVURLAsset(url: url)
            let failure: (NSError) -> RenderingError = { error in Task.isCancelled ? .cancelled : .operationFailed(.failed, error) }
            let (descriptions, natural) = try await RenderingError.bridging(as: failure) { try await read(asset.shownVideoTrack()).load(.formatDescriptions, .naturalSize) }
            let isDeep = descriptions.contains { description in description.extensions[.bitsPerComponent]?.propertyListRepresentation as? Int ?? UInt8.bitWidth > UInt8.bitWidth }
            let layout = (isDeep && range != .sdr ? BitmapLayout.rgba16Float : .rgba8).covering(range)
            let sizes = try (descriptions.isEmpty ? [natural] : descriptions.map { description in description.presentationDimensions() }).map { size throws(RenderingError) in
                let (width, height) = try size.fittedPixels(longestSide: selection.region == nil ? selection.longestSide ?? .max : .max)
                return (width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
            }
            let reservation = try await memory.reserve((selection.longestSide == nil ? 1 : 2) * memory.admit(sizes))
            let image = try await RenderingError.bridging(as: failure) {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                generator.dynamicRangePolicy = range == .sdr ? .forceSDR : .matchSource
                generator.maximumSize = (selection.region == nil ? selection.longestSide : nil).map { side in CGSize(width: side, height: side) } ?? .zero
                return try await generator.image(at: CMTime(time)).image
            }
            try RenderingError.checkCancellation()
            return (image, reservation)
        }
    }

    // --- [ENCODING]

    @concurrent public func writeOriginal(to url: URL, as type: UTType, frames: Frames = .primary) async throws(RenderingError) {
        try await scope.withSecurityScope { () async throws(RenderingError) in
            let source = try opened()
            let count = CGImageSourceGetCount(source)
            let indices =
                switch frames {
                case .primary: try [frame(nil, of: source).index]
                case .index(let requested): try [frame(requested, of: source).index]
                case .all: Array(0..<count)
                }
            let isCopy = indices.count == count && CGImageSourceGetType(source) as String? == type.identifier
            let isSequence = indices.count > 1 && [UTType.heif, .heic, .heics].contains(type)
            let options: CFDictionary? = isSequence ? [kCGImagePropertyPrimaryImage: CGImageSourceGetPrimaryImageIndex(source)] as CFDictionary : nil
            let shared = indices.count == count ? [CGImageSourceCopyProperties(source, nil)].compactMap(\.self) : []
            func encode(into destination: CGImageDestination, at _: URL) throws(RenderingError) {
                let pictures = try indices.map { index throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    return (index: index, companions: type.holdsAuxiliaryImages ? try frame(index, of: source).storedCompanions : [:])
                }
                shared.forEach { properties in CGImageDestinationSetProperties(destination, properties) }
                pictures.forEach { index, companions in
                    CGImageDestinationAddImageFromSource(destination, source, index, [kCGImageDestinationPreserveGainMap: true] as CFDictionary)
                    companions.forEach { kind, image in CGImageDestinationAddAuxiliaryDataInfo(destination, kind.identifier, image.info) }
                }
                try destination.finish()
            }
            try await isCopy ? writeFile(at: url, copy) : withImageDestination(to: url, as: type, count: indices.count, options: options, encode)
        }
    }

    @concurrent public func rewrite(to url: URL, _ edit: MetadataEdit? = nil, removingLocation: Bool = false) async throws(RenderingError) {
        try await scope.withSecurityScope { () async throws(RenderingError) in
            let source = try opened()
            let type = try read(CGImageSourceGetType(source).flatMap { identifier in UTType(identifier as String) })
            var options: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: removingLocation]
            switch edit {
            case .tags(let metadata, let merging)?:
                options[kCGImageDestinationMetadata] = metadata
                options[kCGImageDestinationMergeMetadata] = merging
            case .capture? where removingLocation:
                try await writeFile(at: url) { file async throws(RenderingError) in
                    try await rewrite(to: file, removingLocation: true)
                    try await Self.file(file).rewrite(to: file, edit)
                }
                return
            case .capture(let orientation, let date)?:
                options[kCGImageDestinationOrientation] = orientation?.rawValue
                options[kCGImageDestinationDateTime] = date
            case nil: options[kCGImageDestinationMetadata] = removingLocation ? CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) : nil
            }
            try await withImageDestination(to: url, as: type, count: CGImageSourceGetCount(source)) { destination, _ throws(RenderingError) in
                var failure: Unmanaged<CFError>?
                let isWritten = unsafe CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &failure)
                let cause = unsafe failure?.takeRetainedValue()
                try RenderingError.require(isWritten, .unwritten(cause.map { error in error as any Error as NSError }))
            }
        }
    }

    private func copy(to file: URL) async throws(RenderingError) {
        switch self {
        case .file(let url), .movie(let url, _): try await copyFile(from: url, to: file)
        case .data(let data): try RenderingError.bridging(as: RenderingError.unwritten) { try data.write(to: file) }
        }
    }
}

// --- [FRAMES]

private struct StoredPicture: Sendable {
    let index: Int
    let width: Int
    let height: Int
    let orientation: CGImagePropertyOrientation
    let bits: Int
    let isFloating: Bool
    let isGray: Bool
    let isDocument: Bool
    let auxiliaryKinds: Set<AuxiliaryImageKind>
    let companionBytes: Int
    let thumbnails: [SIMD2<Int>]

    var layout: BitmapLayout { BitmapLayout(.init(bits: bits, isFloating: isFloating), isGray: isGray) }

    var bounds: CGRect {
        let isTurned = orientation.rawValue > CGImagePropertyOrientation.downMirrored.rawValue
        return CGRect(x: 0, y: 0, width: isTurned ? height : width, height: isTurned ? width : height)
    }

    private var hasGainMap: Bool { !auxiliaryKinds.isDisjoint(with: AuxiliaryImageKind.gainMaps) }

    func decoding(_ range: DynamicRangeMode?) -> DynamicRangeMode? { range ?? (hasGainMap ? .edr(headroom: 1) : nil) }

    func combines(_ decoding: DynamicRangeMode?) -> Bool { hasGainMap && decoding?.isExtended == true }

    func bytesPerPixel(in decoding: DynamicRangeMode?) -> Int { max(layout.covering(decoding).bytesPerPixel, SIMD4<UInt8>.scalarCount * (1 + (bits - 1) / UInt8.bitWidth)) }

    func holdsThumbnails(for longestSide: Int) -> Bool {
        thumbnails.allSatisfy { size in
            size.min() > 0 && size.max() >= longestSide && abs(Int128(size.x) * Int128(height) - Int128(size.y) * Int128(width)) <= max(width, height)
        }
    }

    func options(_ decoding: DynamicRangeMode?, holds content: field_picture_content) -> [CFString: Any] {
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true]
        options[kCGImageSourceDecodeRequest] = decoding.map { range in range.isExtended ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR }
        options[kCGImageSourceShouldAllowFloat] = content != .color || decoding?.isExtended ?? isFloating
        return options
    }
}

private struct SourceFrame {
    let source: CGImageSource
    let index: Int
    let properties: [CFString: Any]
    let contents: [CFString: Any]

    var isDocument: Bool { CGImageSourceGetType(source) as String? == UTType.pdf.identifier }
    var orientation: CGImagePropertyOrientation { (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up }
    var bits: Int { max(1, properties[kCGImagePropertyDepth] as? Int ?? UInt8.bitWidth) }
    var isFloating: Bool { properties[kCGImagePropertyIsFloat] as? Bool ?? false }
    var thumbnails: [SIMD2<Int>] { sizes(of: kCGImagePropertyThumbnailImages) }
    var companionBytes: Int { sizes(of: kCGImagePropertyAuxiliaryData).reduce(0) { total, size in total + size.x * size.y * MemoryLayout<Float>.stride } }

    var auxiliaryKinds: Set<AuxiliaryImageKind> {
        let listed = contents[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? []
        return Set(listed.lazy.compactMap { entry in entry[kCGImagePropertyAuxiliaryDataType] as? String }.map { kind in AuxiliaryImageKind(kind as CFString) })
    }

    var storedCompanions: [AuxiliaryImageKind: AuxiliaryImage] {
        Dictionary(uniqueKeysWithValues: auxiliaryKinds.subtracting(AuxiliaryImageKind.gainMaps).compactMap { kind in auxiliaryImage(kind).map { image in (kind, image) } })
    }

    var companions: [AuxiliaryImageKind: AuxiliaryImage] { storedCompanions.compactMapKeyedValues { kind, image in image.turned(by: orientation, as: kind) } }

    func auxiliaryImage(_ kind: AuxiliaryImageKind) -> AuxiliaryImage? { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier).flatMap { info in AuxiliaryImage(info) } }

    private func sizes(of list: CFString) -> [SIMD2<Int>] {
        (contents[list] as? [[CFString: Any]] ?? []).map { entry in SIMD2(entry[kCGImagePropertyWidth] as? Int ?? 0, entry[kCGImagePropertyHeight] as? Int ?? 0) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OperationQueue {
    static let reading = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func run<Value: Sendable>(_ work: @escaping @Sendable () throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try RenderingError.checkCancellation()
        let answer = Deferred<Value, RenderingError>()
        addOperation { answer.resolve(with: Result(catching: work)) }
        return try await answer.value()
    }
}

extension TimeZone {
    fileprivate init?(exifOffset text: String) {
        let parts = text.wholeMatch(of: /([+\-])(\d\d):([0-5]\d)/)
        let minutes = parts.flatMap { parts in Int(parts.2).flatMap { hours in Int(parts.3).map { minutes in (parts.1 == "-" ? -1 : 1) * (hours * 60 + minutes) } } }
        switch minutes.flatMap({ minutes in TimeZone(secondsFromGMT: minutes * 60) }) {
        case let zone?: self = zone
        case nil: return nil
        }
    }
}

extension ParseStrategy where Self == Date.ParseStrategy {
    fileprivate static func exif(in zone: TimeZone) -> Self {
        Self(
            format: "\(year: .defaultDigits):\(month: .twoDigits):\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: zone)
    }
}
