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

public enum StreamingPixelLayout: Sendable {
    case rgba8
    case rgba16
    case rgba16Float
    case rgba32Float

    init(bitsPerComponent bits: Int, isFloating: Bool) {
        self =
            switch (bits, isFloating) {
            case (...8, false): .rgba8
            case (...16, false): .rgba16
            case (...16, true): .rgba16Float
            default: .rgba32Float
            }
    }

    init(holding image: CIImage) {
        let picture = image.cgImage
        self.init(bitsPerComponent: picture?.bitsPerComponent ?? UInt8.bitWidth, isFloating: picture?.bitmapInfo.component == .float || image.contentHeadroom > 1)
    }

    public var bitsPerComponent: Int { traits.bitsPerComponent }
    public var bytesPerPixel: Int { traits.bitsPerComponent * SIMD4<UInt8>.scalarCount / UInt8.bitWidth }
    public var ciFormat: CIFormat { traits.ciFormat }
    public var bitmapInfo: CGBitmapInfo { traits.bitmapInfo }
    public var isFloating: Bool { bitmapInfo.component == .float }
    var grayFormat: CIFormat { traits.grayFormat }
    var colorSpace: CGColorSpace { CGColorSpace(name: isFloating ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB() }

    private var traits: (bitsPerComponent: Int, ciFormat: CIFormat, grayFormat: CIFormat, bitmapInfo: CGBitmapInfo) {
        switch self {
        case .rgba8: (8, .RGBA8, .LA8, CGBitmapInfo(alpha: .premultipliedLast))
        case .rgba16: (16, .RGBA16, .LA16, CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order16Little))
        case .rgba16Float: (16, .RGBAh, .LAh, CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little))
        case .rgba32Float: (32, .RGBAf, .LAf, CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little))
        }
    }

    func covering(_ range: DynamicRangeMode?) -> Self {
        switch (range?.isExtended, isFloating) {
        case (nil, _), (true?, true), (false?, false): self
        case (true?, false): .rgba16Float
        case (false?, true): .rgba16
        }
    }
}

@MemberwiseInit(.public) public struct ImageEncoding: ~Sendable {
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
                options[kCGImageDestinationEncodeBaseColorSpace] = base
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

    public enum Metadata: ~Sendable {
        case preserve(location: Bool = true)
        case remove
        case replace(CGImageMetadata)

        fileprivate func resolved(from own: CGImageMetadata?) -> CGImageMetadata? {
            switch self {
            case .preserve(true): own
            case .preserve(false): own?.withoutLocation
            case .remove: nil
            case .replace(let supplied): supplied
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
    public var auxiliaryData: [AuxiliaryImageKind: CFDictionary] = [:]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RASTER_REVISIONS]

extension RasterRevision {
    public func export(
        to url: URL, as encoding: ImageEncoding = ImageEncoding(), region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil, context: CIContext? = nil,
        maximumStripBytes: Int = 4_194_304, within disk: PixelBudget? = nil
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let type = encoding.type ?? UTType(filenameExtension: url.pathExtension) ?? .png
        try requireDestination(url, as: type, count: 1)
        let (extent, width, height) = try pixelBounds(in: region).finitePixelExtent()
        let layout = layout ?? (encoding.range.requiresFloat && !self.layout.isFloating ? .rgba16Float : self.layout)
        let folder = FileManager.default.temporaryDirectory
        let budget: PixelBudget =
            switch disk {
            case let disk?: disk
            case nil: try PixelBudget(ofVolumeHolding: folder)
            }
        try budget.admit(width: width, height: height, bytesPerPixel: layout.bytesPerPixel)
        let bytesPerRow = width * layout.bytesPerPixel
        try RenderingError.require(!encoding.range.requiresFloat || layout.isFloating, .parameters)
        try RenderingError.require(bytesPerRow <= maximumStripBytes, .capacity(bytesPerRow, limit: maximumStripBytes))
        let resolvedSpace = colorSpace ?? outputColorSpace(for: layout)
        let renderContext = context ?? ImagingContextCache.displayP3(for: layout)
        let stripRows = min(height, maximumStripBytes / bytesPerRow)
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
            let samples = try await renderContext.samples(UInt8.self, perPixel: layout.bytesPerPixel, of: image(in: strip), in: strip, format: layout.ciFormat) { destination in
                destination.colorSpace = resolvedSpace
                destination.alphaMode = .premultiplied
                destination.isFlipped = true
            }
            try RenderingError.bridging(as: RenderingError.unwritten) { try file.write(contentsOf: samples) }
        }
        let pixels = try RenderingError.bridging(as: RenderingError.unwritten) { try Data(contentsOf: staging, options: .alwaysMapped) }
        let bitmap = CGDataProvider(data: pixels as CFData).flatMap { provider in
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: layout.bitsPerComponent, bitsPerPixel: layout.bytesPerPixel * UInt8.bitWidth, bytesPerRow: bytesPerRow, space: resolvedSpace,
                bitmapInfo: layout.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        let rendered: CGImage =
            switch bitmap {
            case let bitmap? where layout.isFloating: bitmap.copyWithCalculatedHDRStats() ?? bitmap
            case let bitmap?: bitmap
            case nil: throw .unwritten(nil)
            }
        try withImageDestination(to: url, as: type, count: 1) { destination, file throws(RenderingError) in
            try destination.write(rendered, as: encoding, metadata: encoding.metadata.resolved(from: metadata), orientation: .up) { CGImageSourceCreateWithURL(file as CFURL, nil) }
        }
    }

    @concurrent public func preview(
        maximumPixelDimension: Int, in region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.checkCancellation()
        let image = try image(in: region).fitted(longestSide: maximumPixelDimension).image
        let layout = layout ?? self.layout
        return try await ImagingContextCache.displayP3(for: layout).cgImage(
            of: image, in: image.extent, format: layout.ciFormat, colorSpace: colorSpace ?? outputColorSpace(for: layout), calculatesHDRStats: layout.isFloating, within: memory)
    }

    fileprivate func outputColorSpace(for layout: StreamingPixelLayout) -> CGColorSpace {
        switch (colorSpace, layout.isFloating) {
        case (let source?, false) where source.model == .rgb: CGColorSpaceCreateCopyWithStandardRange(source)
        case (let source?, true) where source.model == .rgb: CGColorSpaceCreateExtendedLinearized(source) ?? layout.colorSpace
        default: layout.colorSpace
        }
    }
}

// --- [IMAGE_DESTINATIONS]

private func requireDestination(_ url: URL, as type: UTType, count: Int) throws(RenderingError) {
    try RenderingError.require(url.isFileURL && count > 0, .parameters)
    switch supportedImageTypes.contains(type.identifier) {
    case true: ()
    case false: throw .refused(RenderingError.Refusal(.unsupported, stating: "\(url.lastPathComponent): \(type.identifier) is no format pictures are written in"))
    }
}

func withImageDestination(to url: URL, as type: UTType, count: Int, options: CFDictionary? = nil, _ write: (CGImageDestination, URL) throws(RenderingError) -> Void) throws(RenderingError) {
    try requireDestination(url, as: type, count: count)
    try replaceFile(at: url) { file throws(RenderingError) in
        switch CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, count, options) {
        case let destination?: try write(destination, file)
        case nil: throw .unwritten(nil)
        }
    }
}

func replaceFile(at url: URL, _ write: (URL) throws(RenderingError) -> Void) throws(RenderingError) {
    let manager = FileManager.default
    try RenderingError.checkCancellation()
    let staging = try RenderingError.bridging(as: RenderingError.unwritten, { try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) })
    defer { _ = Result { try manager.removeItem(at: staging) } }
    let file = staging.appending(path: url.lastPathComponent)
    try write(file)
    try place(file, at: url)
}

package func deliver(to folder: URL, _ write: (URL) async throws(RenderingError) -> [String]) async throws(RenderingError) -> [URL] {
    let manager = FileManager.default
    try RenderingError.checkCancellation()
    let staging = try RenderingError.bridging(as: RenderingError.unwritten) { try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true) }
    defer { _ = Result { try manager.removeItem(at: staging) } }
    return try await write(staging).map { name throws(RenderingError) in
        let url = folder.appending(component: name)
        try place(staging.appending(component: name), at: url)
        return url
    }
}

func place(_ file: URL, at url: URL) throws(RenderingError) {
    try RenderingError.checkCancellation()
    let paths = (FilePath(file), FilePath(url))
    switch paths {
    case (let source?, let destination?):
        let error: Errno? = unsafe source.withPlatformString { sourcePath in
            unsafe destination.withPlatformString { destinationPath in unsafe Darwin.rename(sourcePath, destinationPath) == 0 ? nil : Errno(rawValue: errno) }
        }
        switch error {
        case let error?: throw .unwritten(error as NSError)
        case nil: ()
        }
    default: throw .unwritten(nil)
    }
}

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

extension CGImage {
    public func encoded(as encoding: ImageEncoding = ImageEncoding()) throws(RenderingError) -> Data {
        let encoded = NSMutableData()
        let type = encoding.type ?? .png
        switch supportedImageTypes.contains(type.identifier) ? CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) : nil {
        case let destination?:
            try destination.write(self, as: encoding, metadata: encoding.metadata.resolved(from: nil), orientation: nil) { CGImageSourceCreateWithData(encoded as Data as CFData, nil) }
            return encoded as Data
        case nil: throw .unwritten(nil)
        }
    }
}

extension CGImageDestination {
    fileprivate func write(_ image: CGImage, as encoding: ImageEncoding, metadata: CGImageMetadata?, orientation: CGImagePropertyOrientation?, reopen: () -> CGImageSource?) throws(RenderingError) {
        let auxiliaryData = encoding.auxiliaryData
        let hasGainMap = auxiliaryData[.hdrGainMap] != nil || auxiliaryData[.isoGainMap] != nil
        switch (encoding.range, hasGainMap) {
        case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .unmet(.gainRange)
        default: ()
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
        properties[kCGImageDestinationEncodeRequest] = encoding.range.request
        properties[kCGImageDestinationEncodeRequestOptions] = encoding.range.options
        properties[kCGImageDestinationEmbedThumbnail] = encoding.embedsThumbnail ? true : nil
        properties[kCGImageDestinationImageMaxPixelSize] = encoding.longestSide
        properties[kCGImageDestinationBackgroundColor] = encoding.background
        properties[kCGImagePropertyOrientation] = adjustedMetadata == nil ? nil : orientation?.rawValue
        CGImageDestinationAddImageAndMetadata(self, image, adjustedMetadata, properties as CFDictionary)
        let auxiliaryImages = auxiliaryData.sorted { lhs, rhs in (lhs.key.identifier as String) < (rhs.key.identifier as String) }
        auxiliaryImages.forEach { kind, data in CGImageDestinationAddAuxiliaryDataInfo(self, kind.identifier, data) }
        try finish()
        switch auxiliaryImages.isEmpty ? nil : reopen() {
        case let source?:
            let index = CGImageSourceGetPrimaryImageIndex(source)
            switch auxiliaryImages.first(where: { kind, _ in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier) == nil }) {
            case (let kind, _)?: throw .refused(RenderingError.Refusal(.unfit, stating: "The format holds no \(kind.identifier)"))
            case nil: ()
            }
        case nil where auxiliaryImages.isEmpty: ()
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
