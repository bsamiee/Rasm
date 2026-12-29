internal import AVFoundation
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
public import Foundation
public import ImageIO
public import Rendering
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

extension Data {
    fileprivate var endsPhoto: Bool {
        func last(_ marker: UInt8) -> Index? { range(of: Data([0xFF, marker]), options: .backwards)?.lowerBound }
        return switch (end: last(0xD9), scan: last(0xDA)) {
        case (let end?, let scan?): end > scan
        default: false
        }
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

    package var fileVersion: Stat? {
        url.flatMap { url in FilePath(url) }.flatMap { path in
            switch Result(catching: { try path.stat() }) {
            case .success(let status):
                var revision = status
                revision.st_atim = status.st_mtim
                return revision
            case .failure: return nil
            }
        }
    }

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

    private func read<Value>(_ value: Value?) throws(RenderingError) -> Value {
        switch value {
        case let value?: value
        case nil: throw .unreadable(url)
        }
    }

    private func endsWhole(_ source: CGImageSource) -> Bool {
        switch (CGImageSourceGetType(source) as String?, self) {
        case (UTType.jpeg.identifier, .file(let url)): (try? Data(contentsOf: url, options: .alwaysMapped))?.endsPhoto ?? false
        case (UTType.jpeg.identifier, .data(let data)): data.endsPhoto
        default: true
        }
    }

    // --- [METADATA]

    public func properties(at index: Int? = nil, assuming zone: TimeZone = .current) throws(RenderingError) -> ImageProperties {
        let source = try opened()
        let frame = try frame(index, of: source)
        let exif = frame.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = frame.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String
        let stated = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String).flatMap { offset in TimeZone(identifier: "GMT\(offset)") }
        return ImageProperties(
            type: (CGImageSourceGetType(source) as String?).flatMap { identifier in UTType(identifier) }, pixelWidth: frame.properties[kCGImagePropertyPixelWidth] as? Int ?? 0,
            pixelHeight: frame.properties[kCGImagePropertyPixelHeight] as? Int ?? 0, orientation: frame.orientation, bitsPerComponent: frame.bits, isFloating: frame.isFloating,
            hasAlpha: frame.properties[kCGImagePropertyHasAlpha] as? Bool ?? false, isComplete: CGImageSourceGetStatusAtIndex(source, frame.index) == .statusComplete && endsWhole(source),
            colorProfileName: frame.properties[kCGImagePropertyProfileName] as? String, captured: taken.flatMap { text in try? Date(text, strategy: .exif(in: stated ?? zone)) },
            camera: (tiff[kCGImagePropertyTIFFModel] ?? tiff[kCGImagePropertyTIFFMake]) as? String, lens: exif[kCGImagePropertyExifLensModel] as? String, auxiliaryKinds: frame.auxiliaryKinds,
            frameIndex: frame.index, frameCount: CGImageSourceGetCount(source))
    }

    public func metadata(at index: Int? = nil) throws(RenderingError) -> CGImageMetadata? {
        let source = try opened()
        return try CGImageSourceCopyMetadataAtIndex(source, frame(index, of: source).index, nil)
    }

    public func auxiliaryImage(_ kind: AuxiliaryImageKind, at index: Int? = nil) throws(RenderingError) -> AuxiliaryImage? {
        try RenderingError.checkCancellation()
        let image = try frame(index, of: opened()).auxiliaryImage(kind)
        try RenderingError.checkCancellation()
        return image
    }

    // --- [DECODING]

    @concurrent public func decode(
        longestSide: Int, at index: Int? = nil, in region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false,
        within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.require(longestSide > 0, .parameters)
        try RenderingError.checkCancellation()
        let isWhole = region == nil && colorSpace == nil
        func shown(_ picture: RasterRevision) async throws(RenderingError) -> CGImage {
            try await picture.preview(longestSide: longestSide, in: region, layout: picture.layout.covering(range), colorSpace: colorSpace, within: memory)
        }
        switch self {
        case .movie(let url, let time):
            return try await withMoment(of: url, at: time, longestSide: region == nil ? longestSide : nil, range: range, within: memory) { image async throws(RenderingError) in
                try await isWhole ? image : shown(RasterRevision(image))
            }
        case .file, .data:
            let frame = try frame(index, of: opened())
            return switch (frame.isDocument, isWhole) {
            case (true, _): try await page(frame.index, in: region, longestSide: longestSide, colorSpace: colorSpace, within: memory)
            case (false, true): try await thumbnail(of: frame, longestSide: longestSide, range: range, allowsEmbedded: allowsEmbedded, within: memory)
            case (false, false):
                try await withPixels(of: frame, range: range, longestSide: longestSide, in: region, within: memory) { picture async throws(RenderingError) in try await shown(picture) }
            }
        }
    }

    @concurrent public func revision(at index: Int? = nil, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> RasterRevision {
        try RenderingError.checkCancellation()
        let version = fileVersion
        let revision: RasterRevision
        switch self {
        case .movie(let url, let time): revision = try await withMoment(of: url, at: time, longestSide: nil, range: range, within: memory) { image throws(RenderingError) in RasterRevision(image) }
        case .file, .data:
            let frame = try frame(index, of: opened())
            revision =
                try await frame.isDocument
                ? RasterRevision(page(frame.index, in: nil, longestSide: nil, colorSpace: nil, within: memory))
                : withPixels(of: frame, range: range, longestSide: nil, in: nil, within: memory) { picture throws(RenderingError) in picture }
        }
        try RenderingError.checkCancellation()
        return switch fileVersion {
        case version: revision
        default: throw .cancelled
        }
    }

    private func thumbnail(of frame: SourceFrame, longestSide: Int, range: DynamicRangeMode?, allowsEmbedded: Bool, within memory: PixelBudget) async throws(RenderingError) -> CGImage {
        let (width, height) = try size(of: frame)
        let embedded = allowsEmbedded ? frame.contents[kCGImagePropertyThumbnailImages] as? [[CFString: Any]] ?? [] : []
        let candidates = embedded.map { picture in
            (width: picture[kCGImagePropertyWidth] as? Int ?? 0, height: picture[kCGImagePropertyHeight] as? Int ?? 0, bytesPerPixel: SourceFrame.bytesPerPixel(in: picture, range: range))
        }
        let isSufficient =
            !candidates.isEmpty
            && candidates.allSatisfy { wide, high, _ in min(wide, high) > 0 && max(wide, high) >= longestSide && abs(Int128(wide) * Int128(height) - Int128(high) * Int128(width)) <= max(width, height)
            }
        func load(_ sizes: [(width: Int, height: Int, bytesPerPixel: Int)], fromImage: Bool) async throws(RenderingError) -> CGImage? {
            try await memory.holding(memory.admit(sizes)) { () throws(RenderingError) in
                var options = SourceFrame.options(range)
                options[kCGImageSourceCreateThumbnailWithTransform] = true
                options[kCGImageSourceThumbnailMaxPixelSize] = longestSide
                options[kCGImageSourceCreateThumbnailFromImageAlways] = fromImage
                return CGImageSourceCreateThumbnailAtIndex(frame.source, frame.index, options as CFDictionary)
            }
        }
        let supplied = try await isSufficient ? load(candidates, fromImage: false) : nil
        let thumbnail =
            switch supplied {
            case let image?: image
            case nil: try await read(load([(width, height, SourceFrame.bytesPerPixel(in: frame.properties, range: range))], fromImage: true))
            }
        try RenderingError.checkCancellation()
        try memory.admit(thumbnail)
        return thumbnail
    }

    private func withPixels<Value>(
        of frame: SourceFrame, range: DynamicRangeMode?, longestSide: Int?, in region: CGRect?, within memory: PixelBudget, _ use: (RasterRevision) async throws(RenderingError) -> Value
    ) async throws(RenderingError) -> Value {
        let (width, height) = try size(of: frame)
        let isTurned = frame.orientation.rawValue > CGImagePropertyOrientation.downMirrored.rawValue
        let bounds = CGRect(x: 0, y: 0, width: isTurned ? height : width, height: isTurned ? width : height)
        let shown = region.map(bounds.intersection) ?? bounds
        let combinesGainMap = range != .sdr && !frame.auxiliaryKinds.isDisjoint(with: AuxiliaryImageKind.gainMaps)
        let decoding = range ?? .edr(headroom: 1)
        let share = try memory.admit(width: width, height: height, bytesPerPixel: SourceFrame.bytesPerPixel(in: frame.properties, range: combinesGainMap ? decoding : range))
        let (longer, shorter) = (max(shown.width, shown.height), min(shown.width, shown.height))
        let factor = (combinesGainMap ? nil : longestSide).flatMap { side -> Int? in
            let requested = CGFloat(side)
            return [8, 4, 2].first { (factor: Int) in
                let scale = CGFloat(factor)
                return requested * scale <= longer && 2 * scale < shorter
            }
        }
        return try await memory.holding(share) { () async throws(RenderingError) in
            var options = SourceFrame.options(decoding)
            options[kCGImageSourceSubsampleFactor] = factor
            options[kCGImageSourcePrioritizeQuality] = longestSide == nil
            let pixels = try read(CGImageSourceCreateImageAtIndex(frame.source, frame.index, options as CFDictionary))
            try RenderingError.checkCancellation()
            let decoded = CIImage(cgImage: pixels)
            let image = decoded.oriented(frame.orientation)
            let scale = CGAffineTransform(scaleX: bounds.width / image.extent.width, y: bounds.height / image.extent.height)
            let reduced = shown.applying(scale.inverted()).integral
            let (left, bottom): (CGFloat, CGFloat) = (shown.minX > bounds.minX ? 1 : 0, shown.minY > bounds.minY ? 1 : 0)
            let (right, top): (CGFloat, CGFloat) = (shown.maxX < bounds.maxX ? 1 : 0, shown.maxY < bounds.maxY ? 1 : 0)
            let unmixed = CGRect(x: reduced.minX + left, y: reduced.minY + bottom, width: reduced.width - left - right, height: reduced.height - bottom - top)
            let stated = pixels.width < width ? image.cropped(to: unmixed).clampedToExtent().transformed(by: scale).cropped(to: bounds) : image
            let layout = BitmapLayout(holding: decoded)
            try memory.admit(pixels, as: layout)
            let companions = longestSide == nil ? frame.companions : [:]
            return try await use(
                RasterRevision(stated, metadata: CGImageSourceCopyMetadataAtIndex(frame.source, frame.index, nil), auxiliaryImages: companions, layout: layout, colorSpace: pixels.colorSpace))
        }
    }

    private func page(_ index: Int, in region: CGRect?, longestSide: Int?, colorSpace: CGColorSpace?, within memory: PixelBudget) async throws(RenderingError) -> CGImage {
        let document: CGPDFDocument? =
            switch self {
            case .file(let url): CGPDFDocument(url as CFURL)
            case .data(let data): CGDataProvider(data: data as CFData).flatMap { provider in CGPDFDocument(provider) }
            case .movie: nil
            }
        let page = try read(document?.page(at: index + 1))
        let box = page.getBoxRect(.cropBox)
        let isTurned = !page.rotationAngle.isMultiple(of: 180)
        let paper = CGRect(x: 0, y: 0, width: isTurned ? box.height : box.width, height: isTurned ? box.width : box.height)
        let area = region.map(paper.intersection) ?? paper
        try RenderingError.require(area.hasFinitePixels, .region)
        let scale = longestSide.map { side in CGFloat(side) / max(area.width, area.height) } ?? 1
        let (width, height) = try area.size.scaledPixels(by: scale)
        let layout = BitmapLayout(.byte, isOpaque: true)
        let space = colorSpace.map { space in CGColorSpaceCreateCopyWithStandardRange(space) } ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return try await memory.holding(memory.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel)) { () throws(RenderingError) in
            switch unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: layout.bitsPerComponent, bytesPerRow: 0, space: space, bitmapInfo: layout.bitmapInfo) {
            case let context?:
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.scaleBy(x: CGFloat(width) / area.width, y: CGFloat(height) / area.height)
                context.translateBy(x: -area.minX, y: -area.minY)
                context.concatenate(page.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true))
                context.drawPDFPage(page)
                return try read(context.makeImage())
            case nil: throw .unavailable(.bitmapContext(width: width, height: height))
            }
        }
    }

    private func withMoment<Value>(
        of url: URL, at time: Duration, longestSide: Int?, range: DynamicRangeMode?, within memory: PixelBudget, _ use: (CGImage) async throws(RenderingError) -> Value
    ) async throws(RenderingError) -> Value {
        let asset = AVURLAsset(url: url)
        let failure: (NSError) -> RenderingError = { _ in Task.isCancelled ? .cancelled : .unreadable(url) }
        let sizes: [CGSize] = try await RenderingError.bridging(as: failure) {
            let track = try await read(asset.shownVideoTrack())
            let descriptions = try await track.load(.formatDescriptions)
            return switch descriptions.isEmpty {
            case false: descriptions.map { $0.presentationDimensions() }
            case true: [try await track.load(.naturalSize)]
            }
        }
        let layout = BitmapLayout.rgba8.covering(range)
        let share = try memory.admit(
            sizes.map { size throws(RenderingError) in
                let (width, height) = try size.fittedPixels(longestSide: longestSide ?? .max)
                return (width, height, layout.bytesPerPixel)
            })
        return try await memory.holding(share) { () async throws(RenderingError) in
            let image = try await RenderingError.bridging(as: failure) {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                generator.dynamicRangePolicy = layout.isFloating ? .matchSource : .forceSDR
                generator.maximumSize = longestSide.map { side in CGSize(width: side, height: side) } ?? .zero
                return try await generator.image(at: CMTime(time)).image
            }
            try RenderingError.checkCancellation()
            try memory.admit(image, as: layout)
            return try await use(image)
        }
    }

    private func size(of frame: SourceFrame) throws(RenderingError) -> (width: Int, height: Int) {
        try (read(frame.properties[kCGImagePropertyPixelWidth] as? Int), read(frame.properties[kCGImagePropertyPixelHeight] as? Int))
    }

    // --- [ENCODING]

    @concurrent public func writeOriginal(to url: URL, as type: UTType, frames: Frames = .primary) async throws(RenderingError) {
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
        func encode(into destination: CGImageDestination, at _: URL) throws(RenderingError) {
            switch (frames, CGImageSourceCopyProperties(source, nil)) {
            case (.all, let properties?): CGImageDestinationSetProperties(destination, properties)
            default: ()
            }
            _ = try indices.map { index throws(RenderingError) in
                try RenderingError.checkCancellation()
                let frame = try frame(index, of: source)
                let companions = type.holdsAuxiliaryImages ? frame.auxiliaryKinds.subtracting(AuxiliaryImageKind.gainMaps) : []
                CGImageDestinationAddImageFromSource(destination, source, index, [kCGImageDestinationPreserveGainMap: true] as CFDictionary)
                companions.compactMap { kind in frame.auxiliaryImage(kind).map { image in (kind, image) } }.forEach { kind, image in
                    CGImageDestinationAddAuxiliaryDataInfo(destination, kind.identifier, image.info)
                }
            }
            try destination.finish()
        }
        try await isCopy ? writeFile(at: url, copy) : withImageDestination(to: url, as: type, count: indices.count, options: options, encode)
        return
    }

    @concurrent public func rewrite(to url: URL, _ edit: MetadataEdit? = nil, removingLocation: Bool = false) async throws(RenderingError) {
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
            switch unsafe CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &failure) {
            case true: ()
            case false: throw .unwritten(unsafe failure.map { error in unsafe error.takeRetainedValue() as any Error as NSError })
            }
        }
    }

    private func copy(to file: URL) throws(RenderingError) {
        try RenderingError.bridging(as: RenderingError.unwritten) {
            switch self {
            case .file(let url), .movie(let url, _): try FileManager.default.copyItem(at: url, to: file)
            case .data(let data): try data.write(to: file)
            }
        }
    }
}

// --- [FRAMES]

private struct SourceFrame {
    let source: CGImageSource
    let index: Int
    let properties: [CFString: Any]
    let contents: [CFString: Any]

    var isDocument: Bool { CGImageSourceGetType(source) as String? == UTType.pdf.identifier }
    var orientation: CGImagePropertyOrientation { (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up }
    var bits: Int { Self.bits(in: properties) }
    var isFloating: Bool { Self.isFloating(properties) }

    var auxiliaryKinds: Set<AuxiliaryImageKind> {
        let listed = contents[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? []
        return Set(listed.lazy.compactMap { entry in entry[kCGImagePropertyAuxiliaryDataType] as? String }.map { kind in AuxiliaryImageKind(kind as CFString) })
    }

    var companions: [AuxiliaryImageKind: AuxiliaryImage] {
        let kinds = auxiliaryKinds.subtracting(AuxiliaryImageKind.gainMaps)
        return Dictionary(uniqueKeysWithValues: kinds.compactMap { kind in auxiliaryImage(kind)?.turned(by: orientation, as: kind).map { image in (kind, image) } })
    }

    func auxiliaryImage(_ kind: AuxiliaryImageKind) -> AuxiliaryImage? { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier).flatMap { info in AuxiliaryImage(info) } }

    // --- [STORAGE]

    private static func bits(in properties: [CFString: Any]) -> Int { max(1, properties[kCGImagePropertyDepth] as? Int ?? UInt8.bitWidth) }

    private static func isFloating(_ properties: [CFString: Any]) -> Bool { properties[kCGImagePropertyIsFloat] as? Bool ?? false }

    static func bytesPerPixel(in properties: [CFString: Any], range: DynamicRangeMode?) -> Int {
        let bits = bits(in: properties)
        let layout = BitmapLayout(BitmapLayout.Depth(bits: bits, isFloating: isFloating(properties))).covering(range)
        return max(layout.bytesPerPixel, SIMD4<UInt8>.scalarCount * (1 + (bits - 1) / UInt8.bitWidth))
    }

    static func options(_ range: DynamicRangeMode?) -> [CFString: Any] {
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true]
        options[kCGImageSourceDecodeRequest] = range.map { $0.isExtended ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR }
        options[kCGImageSourceShouldAllowFloat] = range.map(\.isExtended)
        return options
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ParseStrategy where Self == Date.ParseStrategy {
    fileprivate static func exif(in zone: TimeZone) -> Self {
        Self(
            format: "\(year: .defaultDigits):\(month: .twoDigits):\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: zone)
    }
}
