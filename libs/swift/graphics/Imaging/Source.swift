internal import AVFoundation
internal import AsyncAlgorithms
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

    private let value: String

    public init(_ identifier: CFString) { value = identifier as String }

    public var identifier: CFString { value as CFString }
}

public struct ImageProperties: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: CGImagePropertyOrientation
    public let hasAlpha: Bool
    public let colorProfileName: String?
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

    private func openSource() throws(RenderingError) -> CGImageSource {
        let reading = [kCGImageSourceShouldCache: false] as CFDictionary
        let source: CGImageSource? =
            switch self {
            case .file(let url): url.isFileURL ? CGImageSourceCreateWithURL(url as CFURL, reading) : nil
            case .data(let data): CGImageSourceCreateWithData(data as CFData, reading)
            case .movie: nil
            }
        return try read(source.flatMap { source in CGImageSourceGetCount(source) > 0 ? source : nil })
    }

    private func isDocument(_ source: CGImageSource) -> Bool { CGImageSourceGetType(source) as String? == UTType.pdf.identifier }

    private func index(_ requestedIndex: Int?, in source: CGImageSource) throws(RenderingError) -> Int {
        let resolved = requestedIndex ?? CGImageSourceGetPrimaryImageIndex(source)
        return switch resolved {
        case 0..<CGImageSourceGetCount(source): resolved
        default: throw .unmet(.parameters)
        }
    }

    private func read<Value>(_ value: Value?) throws(RenderingError) -> Value {
        switch value {
        case let value?: value
        case nil: throw .unreadableImage(url)
        }
    }

    // --- [METADATA]

    public func properties(at requestedIndex: Int? = nil) throws(RenderingError) -> ImageProperties {
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let (properties, orientation) = try properties(of: source, at: index)
        return ImageProperties(
            pixelWidth: properties[kCGImagePropertyPixelWidth] as? Int ?? 0, pixelHeight: properties[kCGImagePropertyPixelHeight] as? Int ?? 0, orientation: orientation,
            hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false, colorProfileName: properties[kCGImagePropertyProfileName] as? String,
            auxiliaryKinds: auxiliaryKinds(listedIn: contents(of: source, at: index)), frameIndex: index, frameCount: CGImageSourceGetCount(source))
    }

    private func contents(of source: CGImageSource, at index: Int) -> [CFString: Any] {
        let file = (CGImageSourceCopyProperties(source, nil) as? [CFString: Any])?[kCGImagePropertyFileContentsDictionary] as? [CFString: Any]
        let images = file?[kCGImagePropertyImages] as? [[CFString: Any]] ?? []
        return images.enumerated().first { position, image in (image[kCGImagePropertyImageIndex] as? Int ?? position) == index }?.element ?? [:]
    }

    private func auxiliaryKinds(listedIn contents: [CFString: Any]) -> Set<AuxiliaryImageKind> {
        let listed = contents[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? []
        return Set(listed.lazy.compactMap { entry in entry[kCGImagePropertyAuxiliaryDataType] as? String }.map { kind in AuxiliaryImageKind(kind as CFString) })
    }

    public func auxiliaryData(ofType type: AuxiliaryImageKind, at requestedIndex: Int? = nil) throws(RenderingError) -> CFDictionary? {
        try RenderingError.checkCancellation()
        let source = try openSource()
        let index = try index(requestedIndex, in: source)
        let data = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type.identifier)
        try RenderingError.checkCancellation()
        return data
    }

    private func properties(of source: CGImageSource, at index: Int) throws(RenderingError) -> ([CFString: Any], CGImagePropertyOrientation) {
        let values = try read(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
        return (values, (values[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up)
    }

    // --- [DECODING]

    @concurrent public func decode(
        maximumPixelDimension: Int, at requestedIndex: Int? = nil, in region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, allowsEmbedded: Bool = false,
        within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.require(maximumPixelDimension > 0, .parameters)
        try RenderingError.checkCancellation()
        let isWhole = region == nil && colorSpace == nil
        func preview(_ revision: RasterRevision) async throws(RenderingError) -> CGImage {
            let layout: StreamingPixelLayout? = range.map { range in range.isExtended ? .rgba16Float : .rgba8 }
            return try await revision.preview(maximumPixelDimension: maximumPixelDimension, in: region, layout: layout, colorSpace: colorSpace, within: memory)
        }
        switch self {
        case .movie(let url, let time):
            let image = try await frame(of: url, at: time, longestSide: region == nil ? maximumPixelDimension : nil, range: range, within: memory)
            return try await isWhole ? image : preview(RasterRevision(image))
        case .file, .data:
            let source = try openSource()
            let index = try index(requestedIndex, in: source)
            return switch (isDocument(source), isWhole) {
            case (true, _): try page(index, in: region, longestSide: maximumPixelDimension, colorSpace: colorSpace, within: memory)
            case (false, true): try thumbnail(of: source, at: index, longestSide: maximumPixelDimension, range: range, allowsEmbedded: allowsEmbedded, within: memory)
            case (false, false): try await preview(pixels(of: source, at: index, range: range, longestSide: maximumPixelDimension, in: region, within: memory))
            }
        }
    }

    @concurrent public func revision(at requestedIndex: Int? = nil, range: DynamicRangeMode? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> RasterRevision {
        try RenderingError.checkCancellation()
        let version = fileVersion
        let revision: RasterRevision
        switch self {
        case .movie(let url, let time): revision = try await RasterRevision(frame(of: url, at: time, longestSide: nil, range: range, within: memory))
        case .file, .data:
            let source = try openSource()
            let index = try index(requestedIndex, in: source)
            revision =
                try isDocument(source)
                ? RasterRevision(page(index, in: nil, longestSide: nil, colorSpace: nil, within: memory)) : pixels(of: source, at: index, range: range, longestSide: nil, in: nil, within: memory)
        }
        try RenderingError.checkCancellation()
        return switch fileVersion {
        case version: revision
        default: throw .cancelled
        }
    }

    private func thumbnail(of source: CGImageSource, at index: Int, longestSide: Int, range: DynamicRangeMode?, allowsEmbedded: Bool, within memory: PixelBudget) throws(RenderingError) -> CGImage {
        let properties = try properties(of: source, at: index).0
        let (width, height) = try size(in: properties)
        let embedded = allowsEmbedded ? contents(of: source, at: index)[kCGImagePropertyThumbnailImages] as? [[CFString: Any]] ?? [] : []
        let candidates = embedded.map { picture in
            (width: picture[kCGImagePropertyWidth] as? Int ?? 0, height: picture[kCGImagePropertyHeight] as? Int ?? 0, bytesPerPixel: bytesPerPixel(in: picture, range: range))
        }
        func load(_ sizes: [(width: Int, height: Int, bytesPerPixel: Int)], fromImage: Bool) throws(RenderingError) -> CGImage? {
            try memory.admit(sizes)
            try RenderingError.checkCancellation()
            var options = decodeOptions(range)
            options[kCGImageSourceCreateThumbnailWithTransform] = true
            options[kCGImageSourceThumbnailMaxPixelSize] = longestSide
            options[kCGImageSourceCreateThumbnailFromImageAlways] = fromImage
            return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        }
        let sufficient = candidates.allSatisfy { wide, high, _ in
            min(wide, high) > 0 && max(wide, high) >= longestSide && abs(Int128(wide) * Int128(height) - Int128(high) * Int128(width)) <= max(width, height)
        }
        let supplied: CGImage? =
            switch candidates.count {
            case 1... where sufficient: try load(candidates, fromImage: false)
            default: nil
            }
        let thumbnail =
            switch supplied {
            case let image?: image
            case nil: try read(load([(width, height, bytesPerPixel(in: properties, range: range))], fromImage: true))
            }
        try RenderingError.checkCancellation()
        try memory.admit(thumbnail)
        return thumbnail
    }

    private func pixels(of source: CGImageSource, at index: Int, range: DynamicRangeMode?, longestSide: Int?, in region: CGRect?, within memory: PixelBudget) throws(RenderingError) -> RasterRevision {
        let (properties, orientation) = try properties(of: source, at: index)
        let (width, height) = try size(in: properties)
        let isTurned = orientation.rawValue > CGImagePropertyOrientation.downMirrored.rawValue
        let bounds = CGRect(x: 0, y: 0, width: isTurned ? height : width, height: isTurned ? width : height)
        let shown = region.map(bounds.intersection) ?? bounds
        let gainMaps: Set<AuxiliaryImageKind> = [.hdrGainMap, .isoGainMap]
        let combinesGainMap = range != .sdr && !auxiliaryKinds(listedIn: contents(of: source, at: index)).isDisjoint(with: gainMaps)
        let decoding = range ?? .edr(headroom: 1)
        try memory.admit(width: width, height: height, bytesPerPixel: bytesPerPixel(in: properties, range: combinesGainMap ? decoding : range))
        try RenderingError.checkCancellation()
        let (longer, shorter) = (max(shown.width, shown.height), min(shown.width, shown.height))
        let factor = (combinesGainMap ? nil : longestSide).flatMap { side -> Int? in
            let requested = CGFloat(side)
            return [8, 4, 2].first { (factor: Int) in
                let scale = CGFloat(factor)
                return requested * scale <= longer && 2 * scale < shorter
            }
        }
        var options = decodeOptions(decoding)
        options[kCGImageSourceSubsampleFactor] = factor
        let pixels = try read(CGImageSourceCreateImageAtIndex(source, index, options as CFDictionary))
        let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil)
        try RenderingError.checkCancellation()
        let decoded = CIImage(cgImage: pixels)
        let image = decoded.oriented(orientation)
        let scale = CGAffineTransform(scaleX: bounds.width / image.extent.width, y: bounds.height / image.extent.height)
        let reduced = shown.applying(scale.inverted()).integral
        let (left, bottom): (CGFloat, CGFloat) = (shown.minX > bounds.minX ? 1 : 0, shown.minY > bounds.minY ? 1 : 0)
        let (right, top): (CGFloat, CGFloat) = (shown.maxX < bounds.maxX ? 1 : 0, shown.maxY < bounds.maxY ? 1 : 0)
        let unmixed = CGRect(x: reduced.minX + left, y: reduced.minY + bottom, width: reduced.width - left - right, height: reduced.height - bottom - top)
        let stated = pixels.width < width ? image.cropped(to: unmixed).clampedToExtent().transformed(by: scale).cropped(to: bounds) : image
        let layout: StreamingPixelLayout = decoded.contentHeadroom > 1 || pixels.bitsPerComponent > UInt8.bitWidth ? .rgba16Float : .rgba8
        try memory.admit(pixels, as: layout)
        return try RasterRevision(stated, metadata: metadata, layout: layout, colorSpace: pixels.colorSpace)
    }

    private func page(_ index: Int, in region: CGRect?, longestSide: Int?, colorSpace: CGColorSpace?, within memory: PixelBudget) throws(RenderingError) -> CGImage {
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
        let layout = StreamingPixelLayout.rgba8
        try memory.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
        let space = colorSpace.map { space in CGColorSpaceCreateCopyWithStandardRange(space) } ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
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

    @concurrent private func frame(of url: URL, at time: Duration, longestSide: Int?, range: DynamicRangeMode?, within memory: PixelBudget) async throws(RenderingError) -> CGImage {
        let asset = AVURLAsset(url: url)
        let failure: (NSError) -> RenderingError = { _ in Task.isCancelled ? .cancelled : .unreadableImage(url) }
        let sizes: [CGSize] = try await RenderingError.bridging(as: failure) {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try await read(tracks.async.first { track in try await track.load(.isEnabled) })
            let descriptions = try await track.load(.formatDescriptions)
            return switch descriptions.isEmpty {
            case false: descriptions.map { $0.presentationDimensions() }
            case true: [try await track.load(.naturalSize)]
            }
        }
        let layout: StreamingPixelLayout = range?.isExtended == true ? .rgba16Float : .rgba8
        try memory.admit(
            sizes.map { size throws(RenderingError) in
                let (width, height) = try size.fittedPixels(longestSide: longestSide ?? .max)
                return (width, height, layout.bytesPerPixel)
            })
        try RenderingError.checkCancellation()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.dynamicRangePolicy = layout == .rgba16Float ? .matchSource : .forceSDR
        generator.maximumSize = longestSide.map { side in CGSize(width: side, height: side) } ?? .zero
        let moment = CMTime(seconds: time / .seconds(1), preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        let frame = try await RenderingError.bridging(as: failure) { try await generator.image(at: moment).image }
        try RenderingError.checkCancellation()
        try memory.admit(frame, as: layout)
        return frame
    }

    private func size(in properties: [CFString: Any]) throws(RenderingError) -> (width: Int, height: Int) {
        try (read(properties[kCGImagePropertyPixelWidth] as? Int), read(properties[kCGImagePropertyPixelHeight] as? Int))
    }

    private func bytesPerPixel(in properties: [CFString: Any], range: DynamicRangeMode?) -> Int {
        let bits = max(1, properties[kCGImagePropertyDepth] as? Int ?? UInt8.bitWidth)
        let layout: StreamingPixelLayout = range?.isExtended == true || bits > UInt8.bitWidth ? .rgba16Float : .rgba8
        return max(layout.bytesPerPixel, SIMD4<UInt8>.scalarCount * (1 + (bits - 1) / UInt8.bitWidth))
    }

    private func decodeOptions(_ range: DynamicRangeMode?) -> [CFString: Any] {
        var options: [CFString: Any] = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true]
        options[kCGImageSourceDecodeRequest] = range.map { $0.isExtended ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR }
        options[kCGImageSourceShouldAllowFloat] = range.map(\.isExtended)
        return options
    }

    // --- [ENCODING]

    public func writeOriginal(to url: URL, as type: UTType, frames: Frames = .primary) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let source = try openSource()
        let selected: Int? =
            switch frames {
            case .primary: try index(nil, in: source)
            case .index(let requested): try index(requested, in: source)
            case .all: nil
            }
        switch (frames, CGImageSourceGetType(source) as String? == type.identifier) {
        case (.all, true): try replaceFile(at: url) { file throws(RenderingError) in try RenderingError.bridging(as: RenderingError.exportFailed) { try bytes().write(to: file) } }
        default: try encode(source, frames: frames, selected: selected, to: url, as: type)
        }
    }

    public func rewrite(to url: URL, _ edit: MetadataEdit? = nil, removingLocation: Bool = false) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let source = try openSource()
        let type = try read(CGImageSourceGetType(source).flatMap { identifier in UTType(identifier as String) })
        var options: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: removingLocation]
        switch edit {
        case .tags(let metadata, let merging)?:
            options[kCGImageDestinationMetadata] = metadata
            options[kCGImageDestinationMergeMetadata] = merging
        case .capture? where removingLocation:
            try replaceFile(at: url) { staged throws(RenderingError) in
                try rewrite(to: staged, removingLocation: true)
                try Self.file(staged).rewrite(to: staged, edit)
            }
            return
        case .capture(let orientation, let date)?:
            options[kCGImageDestinationOrientation] = orientation?.rawValue
            options[kCGImageDestinationDateTime] = date
        case nil: options[kCGImageDestinationMetadata] = removingLocation ? CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) : nil
        }
        try withImageDestination(to: url, as: type, count: CGImageSourceGetCount(source)) { destination, _ throws(RenderingError) in
            var failure: Unmanaged<CFError>?
            switch unsafe CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &failure) {
            case true: ()
            case false: throw .exportFailed(unsafe failure.map { error in unsafe error.takeRetainedValue() as any Error as NSError })
            }
        }
    }

    private func bytes() throws(any Error) -> Data {
        switch self {
        case .file(let url), .movie(let url, _): try Data(contentsOf: url, options: .alwaysMapped)
        case .data(let data): data
        }
    }

    private func encode(_ source: CGImageSource, frames: Frames, selected: Int?, to url: URL, as type: UTType) throws(RenderingError) {
        let indices = selected.map { $0..<($0 + 1) } ?? 0..<CGImageSourceGetCount(source)
        let options: CFDictionary? =
            switch frames {
            case .all where [UTType.heif, .heic, .heics].contains(type): [kCGImagePropertyPrimaryImage: try index(nil, in: source)] as CFDictionary
            default: nil
            }
        try withImageDestination(to: url, as: type, count: indices.count, options: options) { destination, _ throws(RenderingError) in
            switch (frames, CGImageSourceCopyProperties(source, nil)) {
            case (.all, let properties?): CGImageDestinationSetProperties(destination, properties)
            default: ()
            }
            let options = [kCGImageDestinationPreserveGainMap: true] as CFDictionary
            _ = try indices.map { index throws(RenderingError) in
                try RenderingError.checkCancellation()
                CGImageDestinationAddImageFromSource(destination, source, index, options)
            }
            try destination.finish()
        }
    }
}
