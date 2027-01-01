internal import AVFoundation
internal import Algorithms
internal import Concurrency
public import CoreGraphics
internal import CoreMedia
internal import Encoding
internal import Files
public import Foundation
public import ImageIO
public import Rendering
internal import SchedulingLayout
package import ShadingLayout
internal import Synchronization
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

    public struct Animation: Equatable, Sendable {
        public let timeline: ImageTimeline
        public let frameIndices: [Int]
        public let loopCount: Int?

        public func frameIndex(at time: Duration) -> Int { frameIndices[timeline.index(at: time)] }
    }

    private struct Selection: Sendable {
        var region: CGRect? = nil
        var longestSide: Int? = nil
        var colorSpace: CGColorSpace? = nil
        let range: DynamicRangeMode?

        var isWhole: Bool { region == nil && colorSpace == nil }
        var maximumSide: Int? { region == nil ? longestSide : nil }

        func layout(_ source: BitmapLayout, in range: DynamicRangeMode?) -> BitmapLayout {
            var output = source.covering(range)
            output.isGray = colorSpace.map { space in space.model == .monochrome } ?? output.isGray
            return output
        }
    }

    case file(URL)
    case data(Data)
    case movie(URL, at: Duration = .zero)

    public static let readableTypes = Set<UTType>(imageTypes: CGImageSourceCopyTypeIdentifiers())

    package var fileVersion: Stat? { url.flatMap { url in [url].withSecurityScope { try? url.status()?.contentVersion } } }

    package var url: URL? {
        switch self {
        case .file(let url), .movie(let url, _): url
        case .data: nil
        }
    }

    private var scope: [URL] { [url].compactMap(\.self) }

    private var endsWhole: Bool {
        get throws(RenderingError) {
            var scan = JPEGScan()
            switch self {
            case .data(let data): return scan.finished(in: data) && scan.isWhole
            case .file(let url), .movie(let url, _):
                let path = try read(FilePath(url))
                return try RenderingError.bridging(as: RenderingError.interrupted) {
                    let file = try FileDescriptor.open(path, .readOnly, options: .closeOnExec)
                    return try file.closeAfter {
                        let status = try file.stat()
                        let block = max(1, status.preferredIOBlockSize)
                        let finished = try stride(from: Int64.zero, to: status.size, by: block).contains { offset in
                            try RenderingError.checkCancellation()
                            let length = min(block, Int(status.size - offset))
                            let bytes = try file.readData(fromAbsoluteOffset: offset, length: length)
                            try RenderingError.require(bytes.count == length, .unreadable(url))
                            return scan.finished(in: bytes)
                        }
                        return finished && scan.isWhole
                    }
                }
            }
        }
    }

    private func opened() throws(RenderingError) -> ImageContainer {
        try RenderingError.checkCancellation()
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
            case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
            case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            case .movie: nil
            }
        let opened = try read(source)
        let count = CGImageSourceGetCount(opened)
        try RenderingError.require(count > 0, .unreadable(url))
        return ImageContainer(source: opened, count: count)
    }

    private func read<Value>(_ value: Value?) throws(RenderingError) -> Value { try RenderingError.require(value, or: .unreadable(url)) }

    private func withFrame<Value>(at index: Int?, drawing: Bool = false, _ body: (sending SourceFrame) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try scope.withSecurityScope { () throws(RenderingError) in
            let container = try opened()
            let position = try container.index(index)
            let properties = try read(CGImageSourceCopyPropertiesAtIndex(container.source, position, nil) as? [CFString: Any])
            let entry = ImageContainer.entries(in: container.properties).first { entry in entry.index == position }
            let document: CGPDFDocument? =
                switch (drawing, container.type, self) {
                case (true, .pdf?, .file(let url)): try read(CGPDFDocument(url as CFURL))
                case (true, .pdf?, .data(let data)): try read(CGDataProvider(data: data as CFData).flatMap { provider in CGPDFDocument(provider) })
                default: nil
                }
            let pdf = try document.map { document throws(RenderingError) in (document, try read(document.page(at: position + 1))) }
            return try body(SourceFrame(container: container, index: position, properties: properties, contents: entry?.contents ?? [:], pdf: pdf))
        }
    }

    // --- [METADATA]

    public func frameCount() throws(RenderingError) -> Int { try scope.withSecurityScope { () throws(RenderingError) in try opened().count } }

    public func animation() throws(RenderingError) -> Animation? {
        try scope.withSecurityScope { () throws(RenderingError) in
            let container = try opened()
            let properties = container.properties as? [CFString: Any] ?? [:]
            let sequenceKey: CFString = properties[kCGImagePropertyHEICSDictionary] == nil ? kCGImagePropertyAVISDictionary : kCGImagePropertyHEICSDictionary
            let formats: [(dictionary: CFString, frames: CFString, loop: CFString, unclamped: CFString, delay: CFString)] = [
                (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFFrameInfoArray, kCGImagePropertyGIFLoopCount, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
                (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGFrameInfoArray, kCGImagePropertyAPNGLoopCount, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
                (sequenceKey, kCGImagePropertyHEICSFrameInfoArray, kCGImagePropertyHEICSLoopCount, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
                (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPFrameInfoArray, kCGImagePropertyWebPLoopCount, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime)
            ]
            return try formats.first(where: { keys in properties[keys.dictionary] != nil }).flatMap { keys throws(RenderingError) -> Animation? in
                let sequence = properties[keys.dictionary] as? [CFString: Any] ?? [:]
                let frames = sequence[keys.frames] as? [[CFString: Any]] ?? []
                let listed = frames.count == container.count || !frames.isEmpty && frames.allSatisfy { frame in frame[kCGImagePropertyImageIndex] is Int }
                let positions = listed ? frames.indices : 0..<container.count
                let limit = Double(Int64.max) / Double(positions.count)
                let timed = try positions.map { position throws(RenderingError) -> (index: Int, duration: Duration)? in
                    try RenderingError.checkCancellation()
                    let timing = listed ? frames[position] : [:]
                    let index = try container.index(timing[kCGImagePropertyImageIndex] as? Int ?? position)
                    func delay() -> Double? {
                        let details = CGImageSourceCopyPropertiesAtIndex(container.source, index, nil) as? [CFString: Any]
                        let frame = details?[keys.dictionary] as? [CFString: Any]
                        return frame?[keys.unclamped] as? Double ?? timing[keys.delay] as? Double ?? frame?[keys.delay] as? Double
                    }
                    return try (timing[keys.unclamped] as? Double ?? delay()).flatMap { seconds throws(RenderingError) in
                        try RenderingError.require((0..<limit).contains(seconds), .unreadable(url))
                        let duration = Duration.seconds(seconds)
                        return duration > .zero ? (index, duration) : nil
                    }
                }.compacted()
                var marks = timed.reductions(Duration.zero) { time, frame in time + frame.duration }
                let end = marks.removeLast()
                return marks.isEmpty ? nil : Animation(timeline: .frames(at: marks, until: end), frameIndices: timed.map(\.index), loopCount: sequence[keys.loop] as? Int)
            }
        }
    }

    public func properties(at index: Int? = nil, assuming zone: TimeZone = .current) throws(RenderingError) -> ImageProperties {
        try withFrame(at: index) { frame throws(RenderingError) in
            let exif = frame.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let tiff = frame.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let type = frame.container.type
            let complete = CGImageSourceGetStatusAtIndex(frame.source, frame.index) == .statusComplete
            return ImageProperties(
                type: type, pixelWidth: frame.width, pixelHeight: frame.height, orientation: frame.orientation, bitsPerComponent: frame.bits, isFloating: frame.isFloating,
                hasAlpha: frame.properties[kCGImagePropertyHasAlpha] as? Bool ?? false, isComplete: try complete && type == .jpeg ? endsWhole : complete,
                colorProfileName: frame.properties[kCGImagePropertyProfileName] as? String, captured: Date(exif: exif, assuming: zone),
                camera: (tiff[kCGImagePropertyTIFFModel] ?? tiff[kCGImagePropertyTIFFMake]) as? String, lens: exif[kCGImagePropertyExifLensModel] as? String, auxiliaryKinds: frame.auxiliaryKinds,
                frameIndex: frame.index, frameCount: frame.container.count)
        }
    }

    public func metadata(at index: Int? = nil) throws(RenderingError) -> CGImageMetadata? {
        try scope.withSecurityScope { () throws(RenderingError) in
            let container = try opened()
            return try CGImageSourceCopyMetadataAtIndex(container.source, container.index(index), nil)
        }
    }

    public func auxiliaryImage(_ kind: AuxiliaryImageKind, at index: Int? = nil) throws(RenderingError) -> AuxiliaryImage? {
        try scope.withSecurityScope { () throws(RenderingError) in
            let container = try opened()
            let info = try CGImageSourceCopyAuxiliaryDataInfoAtIndex(container.source, container.index(index), kind.identifier)
            try RenderingError.checkCancellation()
            return try info.map { info throws(RenderingError) in try read(AuxiliaryImage(info)) }
        }
    }

    // --- [DECODING]

    @concurrent public func decode(
        longestSide: Int, at index: Int? = nil, in topLeftRegion: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false,
        within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.require(longestSide > 0, .parameters)
        let selection = Selection(region: topLeftRegion, longestSide: longestSide, colorSpace: colorSpace, range: range)
        func shown(_ picture: RasterRevision, _ reservation: Reservation) async throws(RenderingError) -> CGImage {
            defer { extendLifetime(reservation) }
            return try await picture.preview(
                longestSide: longestSide, in: topLeftRegion, layout: selection.layout(picture.layout, in: range), colorSpace: colorSpace, context: nil, within: memory, holding: reservation)
        }
        switch self {
        case .movie(let url, let time):
            let (image, reservation) = try await moment(of: url, at: time, selection, within: memory)
            return try await selection.isWhole ? image : shown(RasterRevision(image), reservation)
        case .file, .data:
            let stored = try await stored(index)
            let direct: CGImage? =
                switch stored.paper {
                case let paper?: try await page(stored, paper: paper, selection, within: memory)
                case nil where selection.isWhole: try await thumbnail(of: stored, longestSide: longestSide, range: range, allowsEmbedded: allowsEmbedded, within: memory)
                case nil: nil
                }
            switch direct {
            case let image?: return image
            case nil:
                let (picture, reservation) = try await decoded(stored, selection, holds: .color, within: memory)
                return try await shown(picture, reservation)
            }
        }
    }

    @concurrent public func revision(at index: Int? = nil, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> RasterRevision {
        try await revision(at: index, holds: .color, range: range, within: memory)
    }

    @concurrent package func revision(
        at index: Int?, holds content: field_picture_content, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> RasterRevision {
        let selection = Selection(range: range)
        let version = fileVersion
        let picture: RasterRevision
        switch self {
        case .movie(let url, let time): picture = RasterRevision(try await moment(of: url, at: time, selection, within: memory).image)
        case .file, .data:
            let stored = try await stored(index)
            switch stored.paper {
            case let paper?:
                try RenderingError.require(content == .color, .unsupported, stating: "A page is drawn in color and holds no numbers")
                picture = RasterRevision(try await page(stored, paper: paper, selection, within: memory))
            case nil: picture = try await decoded(stored, selection, holds: content, within: memory).picture
            }
        }
        try RenderingError.checkCancellation()
        try RenderingError.require(version == nil || fileVersion == version, .cancelled)
        return picture
    }

    private func stored(_ index: Int?) async throws(RenderingError) -> StoredPicture {
        try await OperationQueue.reading.run { () throws(RenderingError) in try withFrame(at: index, drawing: true) { frame throws(RenderingError) in try StoredPicture(frame, at: url) } }
    }

    private func reading<Value: Sendable>(_ stored: StoredPicture, _ body: @escaping @Sendable (SourceFrame) throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await OperationQueue.reading.run { () throws(RenderingError) in
            try scope.withSecurityScope { () throws(RenderingError) in
                try stored.frame.withLock { frame throws(RenderingError) in
                    defer { CGImageSourceRemoveCacheAtIndex(frame.source, frame.index) }
                    return try body(frame)
                }
            }
        }
    }

    private func thumbnail(of stored: StoredPicture, longestSide: Int, range: DynamicRangeMode?, allowsEmbedded: Bool, within memory: PixelBudget) async throws(RenderingError) -> CGImage? {
        let decoding = stored.decoding(range)
        let source = (stored.width, stored.height, stored.bytesPerPixel(in: decoding))
        let target = try stored.bounds.size.fittedPixels(longestSide: longestSide)
        func load(_ sizes: [(width: Int, height: Int, bytesPerPixel: Int)], fromImage: Bool) async throws(RenderingError) -> CGImage? {
            let reservation = try await memory.reserve(memory.admit(sizes))
            let image = try await reading(stored) { frame in
                defer { extendLifetime(reservation) }
                var options = stored.options(decoding, holds: .color)
                options[kCGImageSourceCreateThumbnailWithTransform] = true
                options[kCGImageSourceThumbnailMaxPixelSize] = longestSide
                options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = false
                options[kCGImageSourceCreateThumbnailFromImageAlways] = fromImage
                return CGImageSourceCreateThumbnailAtIndex(frame.source, frame.index, options as CFDictionary)
            }
            try RenderingError.checkCancellation()
            return image.flatMap { image in
                let fitted = max(image.width, image.height) == max(target.width, target.height) && abs(image.width - target.width) <= 1 && abs(image.height - target.height) <= 1
                let preserves = decoding == .sdr || (image.bitsPerComponent >= stored.layout.bitsPerComponent && (!stored.layout.isFloating || image.bitmapInfo.component == .float))
                return fitted && preserves && (!stored.combines(decoding) || image.contentHeadroom > 1) ? image : nil
            }
        }
        let embedded = allowsEmbedded && stored.holdsThumbnails(for: longestSide) ? stored.thumbnails.map { size in (width: size.x, height: size.y, bytesPerPixel: source.2) } : []
        let supplied = try await embedded.isEmpty ? nil : load(embedded, fromImage: false)
        return switch supplied {
        case let supplied?: supplied
        case nil: try await load([source], fromImage: true)
        }
    }

    private func decoded(
        _ stored: StoredPicture, _ selection: Selection, holds content: field_picture_content, within memory: PixelBudget
    ) async throws(RenderingError) -> (picture: RasterRevision, reservation: Reservation) {
        let (bounds, decoding) = (stored.bounds, content == .color ? stored.decoding(selection.range) : nil)
        let shown = bounds.selecting(selection.region)
        try RenderingError.require(shown.hasFinitePixels, .region)
        let output = try selection.longestSide.map { side throws(RenderingError) in
            let (width, height) = try shown.size.fittedPixels(longestSide: side)
            return try memory.admit(width: width, height: height, bytesPerPixel: selection.layout(stored.layout, in: decoding).bytesPerPixel)
        }
        let factor = selection.longestSide.flatMap { side -> Int? in
            let scale = max(shown.width, shown.height) / CGFloat(side)
            let margin = min(shown.width, shown.height) / 2
            return stored.combines(decoding) ? nil : [8, 4, 2].first { factor in CGFloat(factor) <= scale && CGFloat(factor) < margin }
        }
        func attempt(charging share: Int) async throws(RenderingError) -> (held: (RasterRevision, Reservation)?, needed: Int) {
            let reservation = try await memory.reserve(Int128(share) + Int128(output ?? stored.companionBytes))
            return try await reading(stored) { [self] frame throws(RenderingError) -> (held: (RasterRevision, Reservation)?, needed: Int) in
                defer { extendLifetime(reservation) }
                var options = stored.options(decoding, holds: content)
                options[kCGImageSourceSubsampleFactor] = factor
                options[kCGImageSourcePrioritizeQuality] = factor == nil
                options[kCGComputeHDRStats] = content == .color && (decoding?.isExtended ?? stored.layout.isFloating)
                let image = try read(CGImageSourceCreateImageAtIndex(frame.source, frame.index, options as CFDictionary))
                let needed = try memory.admit(image)
                switch needed {
                case ...share:
                    let tags = output == nil ? CGImageSourceCopyMetadataAtIndex(frame.source, frame.index, nil).flatMap { metadata in CGImageMetadataCreateXMPData(metadata, nil) as Data? } : nil
                    let companions = try output == nil ? frame.companions : [:]
                    let picture = RasterRevision(image, holds: content, orientation: stored.orientation, tags: tags, auxiliaryImages: companions)
                    return ((picture, reservation), needed)
                default: return (nil, needed)
                }
            }
        }
        let first = try await attempt(charging: memory.admit(width: stored.width, height: stored.height, bytesPerPixel: stored.bytesPerPixel(in: decoding)))
        let result = try await first.held == nil ? attempt(charging: first.needed) : first
        try RenderingError.checkCancellation()
        let (picture, reservation) = try RenderingError.require(result.held, or: .unmet(.capacity(result.needed, limit: memory.bytes)))
        return (picture.bounds == bounds ? picture : picture.spread(over: bounds, keeping: shown), reservation)
    }

    private func page(_ stored: StoredPicture, paper: CGRect, _ selection: Selection, within memory: PixelBudget) async throws(RenderingError) -> CGImage {
        let area = paper.selecting(selection.region)
        try RenderingError.require(area.hasFinitePixels, .region)
        let (width, height) = try area.size.scaledPixels(by: selection.longestSide.map { side in CGFloat(side) / max(area.width, area.height) } ?? 1)
        let layout = selection.layout(BitmapLayout(.byte, isOpaque: true), in: selection.range)
        let space =
            selection.colorSpace.flatMap { space in layout.isFloating ? CGColorSpaceCreateExtendedLinearized(space) : CGColorSpaceCreateCopyWithStandardRange(space) }
            ?? (layout.isFloating || layout.isGray ? nil : CGColorSpace(name: CGColorSpace.sRGB)) ?? layout.colorSpace
        let reservation = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel))
        return try await reading(stored) { [self] frame throws(RenderingError) in
            defer { extendLifetime(reservation) }
            let page = try read(frame.pdf?.page)
            let context = try layout.context(width: width, height: height, in: space)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: CGFloat(width) / area.width, y: CGFloat(height) / area.height)
            context.translateBy(x: -area.minX, y: -area.minY)
            context.concatenate(page.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
            return try read(context.makeImage())
        }
    }

    private func moment(of url: URL, at time: Duration, _ selection: Selection, within memory: PixelBudget) async throws(RenderingError) -> (image: CGImage, reservation: Reservation) {
        try await [url].withSecurityScope { () async throws(RenderingError) in
            let asset = AVURLAsset(url: url)
            let range = selection.range
            let (descriptions, natural) = try await RenderingError.bridging(as: RenderingError.interrupted) { try await read(asset.shownVideoTrack()).load(.formatDescriptions, .naturalSize) }
            let isDeep = descriptions.contains { description in description.videoComponentDepth > UInt8.bitWidth }
            let layout = (isDeep && range != .sdr ? BitmapLayout.rgba16Float : .rgba8).covering(range)
            let sizes = try (descriptions.isEmpty ? [natural] : descriptions.map { description in description.presentationDimensions() }).map { size throws(RenderingError) in
                let (width, height) = try size.fittedPixels(longestSide: selection.maximumSide ?? .max)
                return (width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
            }
            let reservation = try await memory.reserve((selection.isWhole ? 1 : 2) * Int128(memory.admit(sizes)))
            try RenderingError.checkCancellation()
            let answer = Deferred<CGImage, RenderingError>()
            let request = Mutex(AVAssetImageGenerator(asset: asset))
            request.withLock { generator in
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                generator.dynamicRangePolicy = range == .sdr ? .forceSDR : .matchSource
                generator.maximumSize = selection.maximumSide.map { side in CGSize(width: side, height: side) } ?? .zero
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(time))]) { _, image, _, result, error in
                    switch (result, image) {
                    case (.succeeded, let image?): answer.resolve(image)
                    case (.cancelled, _): answer.resolve(with: .failure(.cancelled))
                    default: answer.resolve(with: .failure(error.map { cause in RenderingError.interrupted(cause as NSError) } ?? .unreadable(url)))
                    }
                }
            }
            let outcome = await withTaskCancellationHandler {
                await answer.wait()
            } onCancel: {
                request.withLock { generator in generator.cancelAllCGImageGeneration() }
            }
            try RenderingError.checkCancellation()
            return (try outcome.get(), reservation)
        }
    }

    // --- [ENCODING]

    @concurrent public func writeOriginal(to url: URL, as type: UTType, frames: Frames = .primary) async throws(RenderingError) {
        try await scope.withSecurityScope { () async throws(RenderingError) in
            let container = try opened()
            let indices = try container.indices(frames)
            try await indices.count == container.count && container.type == type ? writeFile(at: url, copy) : container.write(indices, to: url, as: type)
        }
    }

    @concurrent public func rewrite(to url: URL, _ edit: MetadataEdit? = nil, removingLocation: Bool = false) async throws(RenderingError) {
        try await scope.withSecurityScope { () async throws(RenderingError) in
            let container = try opened()
            let type = try read(container.type)
            try await withImageDestination(to: url, as: type, count: container.count) { destination, file throws(RenderingError) in
                func intermediate(_ change: MetadataEdit?) throws(RenderingError) -> ImageContainer {
                    let temporary = file.deletingLastPathComponent().appending(component: UUID().uuidString)
                    let output = try RenderingError.require(CGImageDestinationCreateWithURL(temporary as CFURL, type.identifier as CFString, container.count, nil), or: .unwritten(nil))
                    try container.rewrite(to: output, change, removingLocation: change == nil)
                    return try Self.file(temporary).opened()
                }
                switch edit {
                case .capture? where removingLocation: try intermediate(nil).rewrite(to: destination, edit, removingLocation: false)
                case .tags(_, true)? where removingLocation: try intermediate(edit).rewrite(to: destination, nil, removingLocation: true)
                default: try container.rewrite(to: destination, edit, removingLocation: removingLocation)
                }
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

private struct JPEGScan {
    private enum Position: Equatable {
        case start
        case signature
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

    private var position = Position.start
    private var hasLight = false

    var isWhole: Bool { position == .ended }

    mutating func finished(in data: Data) -> Bool {
        data.contains { byte in
            read(byte)
            return position == .ended || position == .broken
        }
    }

    private mutating func read(_ byte: UInt8) {
        func segment(_ code: UInt8, left: Int) -> Position { left > 0 ? .segment(code, left: left) : code == 0xDA ? .light : .marker }
        let previous = position
        position =
            switch (position, byte) {
            case (.start, 0xFF): .signature
            case (.signature, 0xD8): .marker
            case (.start, _), (.signature, _), (.code, 0xD8), (.escape, 0xD8), (.low(_, 0), 0...1): .broken
            case (.marker, 0xFF), (.code, 0xFF): .code
            case (.code, 0x01), (.code, 0xD0...0xD7): .marker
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
        hasLight = hasLight || (position == .light && (previous == .light || previous == .escape && byte == 0))
    }
}

private final class StoredPicture: Sendable {
    let frame: Mutex<SourceFrame>
    let width: Int
    let height: Int
    let orientation: CGImagePropertyOrientation
    let layout: BitmapLayout
    let paper: CGRect?
    let hasGainMap: Bool
    let companionBytes: Int
    let thumbnails: [SIMD2<Int>]

    init(_ selected: sending SourceFrame, at url: URL?) throws(RenderingError) {
        orientation = selected.orientation
        paper = selected.pdf.map { _, page in
            let box = page.getBoxRect(.cropBox)
            return CGRect(origin: .zero, size: page.rotationAngle.isMultiple(of: 180) ? box.size : CGSize(width: box.height, height: box.width))
        }
        (width, height) = (selected.width, selected.height)
        try RenderingError.require(paper != nil || (width > 0 && height > 0), .unreadable(url))
        let gray = selected.properties[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelGray as String
        layout = BitmapLayout(.init(bits: selected.bits, isFloating: selected.isFloating), isGray: gray)
        hasGainMap = !selected.auxiliaryKinds.isDisjoint(with: AuxiliaryImageKind.gainMaps)
        (companionBytes, thumbnails) = (selected.companionBytes, selected.thumbnails)
        frame = Mutex(selected)
    }

    var bounds: CGRect {
        let isTurned = orientation.rawValue > CGImagePropertyOrientation.downMirrored.rawValue
        return CGRect(x: 0, y: 0, width: isTurned ? height : width, height: isTurned ? width : height)
    }

    func decoding(_ range: DynamicRangeMode?) -> DynamicRangeMode? { range ?? (hasGainMap ? .edr(headroom: 1) : nil) }

    func combines(_ decoding: DynamicRangeMode?) -> Bool { hasGainMap && decoding?.isExtended == true }

    func bytesPerPixel(in decoding: DynamicRangeMode?) -> Int { max(layout.covering(decoding).bytesPerPixel, SIMD4<UInt8>.scalarCount * layout.bitsPerComponent / UInt8.bitWidth) }

    func holdsThumbnails(for longestSide: Int) -> Bool {
        thumbnails.allSatisfy { size in size.min() > 0 && size.max() >= longestSide && abs(Int128(size.x) * Int128(height) - Int128(size.y) * Int128(width)) <= max(width, height) }
    }

    func options(_ decoding: DynamicRangeMode?, holds content: field_picture_content) -> [CFString: Any] {
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true]
        options[kCGImageSourceDecodeRequest] = decoding.map { range in range.isExtended ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR }
        options[kCGImageSourceShouldAllowFloat] = content != .color || decoding?.isExtended ?? layout.isFloating
        return options
    }
}

private struct ImageContainer {
    let source: CGImageSource
    let count: Int
    var type: UTType? { (CGImageSourceGetType(source) as String?).flatMap { identifier in UTType(identifier: identifier, allowUndeclared: true) } }
    var properties: CFDictionary? { CGImageSourceCopyProperties(source, nil) }

    func index(_ requested: Int?) throws(RenderingError) -> Int {
        let index = requested ?? CGImageSourceGetPrimaryImageIndex(source)
        try RenderingError.require((0..<count).contains(index), .parameters)
        return index
    }

    func indices(_ frames: ImageSource.Frames) throws(RenderingError) -> Range<Int> {
        let position: Int
        switch frames {
        case .all: return 0..<count
        case .primary: position = try index(nil)
        case .index(let requested): position = try index(requested)
        }
        return position..<(position + 1)
    }

    func auxiliaryData(_ kind: AuxiliaryImageKind, at index: Int) throws(RenderingError) -> CFDictionary {
        try RenderingError.checkCancellation()
        return try RenderingError.require(CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier), or: .unreadable(nil, as: kind.identifier as String))
    }

    static func entries(in properties: CFDictionary?) -> some Sequence<(index: Int, contents: [CFString: Any])> {
        let file = (properties as? [CFString: Any])?[kCGImagePropertyFileContentsDictionary] as? [CFString: Any]
        let images = file?[kCGImagePropertyImages] as? [[CFString: Any]] ?? []
        return images.enumerated().lazy.map { position, image in (index: image[kCGImagePropertyImageIndex] as? Int ?? position, contents: image) }
    }

    func write(_ indices: Range<Int>, to url: URL, as type: UTType) async throws(RenderingError) {
        let sequence = indices.count > 1 && type.isHEIF
        let options: CFDictionary? = sequence ? [kCGImagePropertyPrimaryImage: CGImageSourceGetPrimaryImageIndex(source)] as CFDictionary : nil
        try await withImageDestination(to: url, as: type, count: indices.count, options: options) { destination, _ throws(RenderingError) in
            let whole = indices.count == count
            let paired = type.holdsAuxiliaryImages
            let directory = whole || paired ? properties : nil
            let companions = paired ? Self.companions(in: directory, at: indices) : [:]
            let preserve = [kCGImageDestinationPreserveGainMap: true] as CFDictionary
            switch directory {
            case let directory? where whole: CGImageDestinationSetProperties(destination, directory)
            default: break
            }
            try indices.forEach { index throws(RenderingError) in
                try RenderingError.checkCancellation()
                defer { CGImageSourceRemoveCacheAtIndex(source, index) }
                CGImageDestinationAddImageFromSource(destination, source, index, preserve)
                try companions[index]?.forEach { kind throws(RenderingError) in try CGImageDestinationAddAuxiliaryDataInfo(destination, kind.identifier, auxiliaryData(kind, at: index)) }
            }
            try RenderingError.checkCancellation()
            try destination.finish()
        }
    }

    func rewrite(to destination: CGImageDestination, _ edit: ImageSource.MetadataEdit?, removingLocation: Bool) throws(RenderingError) {
        var options: [CFString: Any] = removingLocation ? [kCGImageMetadataShouldExcludeGPS: true] : [:]
        switch edit {
        case .tags(let metadata, let merging)?:
            options[kCGImageDestinationMetadata] = try removingLocation ? metadata.withoutLocation : metadata
            options[kCGImageDestinationMergeMetadata] = merging
        case .capture(let orientation, let date)?:
            options[kCGImageDestinationOrientation] = orientation?.rawValue
            options[kCGImageDestinationDateTime] = date
        case nil where removingLocation: options[kCGImageDestinationMetadata] = try CGImageSourceCopyMetadataAtIndex(source, index(nil), nil)?.withoutLocation
        case nil: break
        }
        var failure: Unmanaged<CFError>?
        let written = unsafe CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &failure)
        let cause = unsafe failure?.takeRetainedValue()
        try RenderingError.require(written, .unwritten(cause.map { error in error as any Error as NSError }))
    }

    private static func companions(in properties: CFDictionary?, at indices: Range<Int>) -> [Int: Set<AuxiliaryImageKind>] {
        let selected = entries(in: properties).lazy.filter { entry in indices.contains(entry.index) }
        let pairs = selected.compactMap { entry -> (Int, Set<AuxiliaryImageKind>)? in
            let kinds = AuxiliaryImageKind.listed(in: entry.contents).subtracting(AuxiliaryImageKind.gainMaps)
            return kinds.isEmpty ? nil : (entry.index, kinds)
        }
        return Dictionary(pairs, uniquingKeysWith: { first, next in first.union(next) })
    }
}

private struct SourceFrame {
    let container: ImageContainer
    let index: Int
    let properties: [CFString: Any]
    let contents: [CFString: Any]
    let pdf: (document: CGPDFDocument, page: CGPDFPage)?

    var source: CGImageSource { container.source }
    var width: Int { properties[kCGImagePropertyPixelWidth] as? Int ?? 0 }
    var height: Int { properties[kCGImagePropertyPixelHeight] as? Int ?? 0 }
    var orientation: CGImagePropertyOrientation { (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up }
    var bits: Int { max(1, properties[kCGImagePropertyDepth] as? Int ?? UInt8.bitWidth) }
    var isFloating: Bool { properties[kCGImagePropertyIsFloat] as? Bool ?? false }
    var thumbnails: [SIMD2<Int>] {
        (contents[kCGImagePropertyThumbnailImages] as? [[CFString: Any]] ?? []).map { entry in SIMD2(entry[kCGImagePropertyWidth] as? Int ?? 0, entry[kCGImagePropertyHeight] as? Int ?? 0) }
    }
    var companionBytes: Int {
        let listed = contents[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? []
        return Int(
            clamping: listed.reduce(Int128.zero) { total, entry in
                let width = Int128(max(0, entry[kCGImagePropertyWidth] as? Int ?? 0))
                let height = Int128(max(0, entry[kCGImagePropertyHeight] as? Int ?? 0))
                let pitch = Int128(entry[kCGImagePropertyBytesPerRow] as? Int ?? 0)
                let row = min(Int128(Int.max), pitch > 0 ? pitch : width * Int128(MemoryLayout<Float>.stride))
                return min(Int128(Int.max), total + row * height)
            })
    }

    var auxiliaryKinds: Set<AuxiliaryImageKind> { AuxiliaryImageKind.listed(in: contents) }

    var companions: [AuxiliaryImageKind: AuxiliaryImage] {
        get throws(RenderingError) {
            try Dictionary(
                uniqueKeysWithValues: auxiliaryKinds.subtracting(AuxiliaryImageKind.gainMaps).map { kind throws(RenderingError) in
                    let info = try container.auxiliaryData(kind, at: index)
                    return (kind, try AuxiliaryImage(info, turnedBy: orientation, as: kind))
                })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OperationQueue {
    static let reading = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func run<Value: Sendable>(_ work: @escaping @Sendable () throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try RenderingError.checkCancellation()
        let answer = Deferred<Value, RenderingError>()
        let operation = BlockOperation { answer.resolve(with: Result(catching: work)) }
        return try await withTaskCancellationHandler { () async throws(RenderingError) in
            addOperation(operation)
            return try await answer.value()
        } onCancel: {
            operation.cancel()
        }
    }
}

extension TimeZone {
    private nonisolated(unsafe) static let exifOffset = /([+\-])([0-9]{2}):([0-5][0-9])/

    fileprivate init?(exifOffset text: String) {
        let parts = unsafe text.wholeMatch(of: Self.exifOffset)
        let minutes = parts.flatMap { parts in Int(parts.2).flatMap { hours in Int(parts.3).map { minutes in (parts.1 == "-" ? -1 : 1) * (hours * 60 + minutes) } } }
        switch minutes.flatMap({ minutes in TimeZone(secondsFromGMT: minutes * 60) }) {
        case let zone?: self = zone
        case nil: return nil
        }
    }
}

extension Date {
    fileprivate init?(exif: [CFString: Any], assuming zone: TimeZone) {
        let place: TimeZone? = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String).map(TimeZone.init(exifOffset:)) ?? zone
        switch (exif[kCGImagePropertyExifDateTimeOriginal] as? String, place) {
        case (let text?, let place?):
            let strategy = Date.ParseStrategy(
                format:
                    "\(year: .defaultDigits):\(month: .twoDigits):\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                locale: Locale(identifier: "en_US_POSIX"), timeZone: place, isLenient: false)
            let digits = (exif[kCGImagePropertyExifSubsecTimeOriginal] as? String)?.trimmingCharacters(in: .whitespaces)
            let fraction = digits.flatMap { digits in digits.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } ? TimeInterval("0.\(digits)") : nil }
            do { self = try Date(text, strategy: strategy).addingTimeInterval(fraction ?? 0) } catch { return nil }
        default: return nil
        }
    }
}
