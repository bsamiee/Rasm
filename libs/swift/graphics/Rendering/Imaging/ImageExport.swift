internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Darwin
public import Foundation
public import ImageIO
internal import System
public import UniformTypeIdentifiers

// --- [VALUES] --------------------------------------------------------------------------

private let supportedImageTypes = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])

// --- [TYPES] ---------------------------------------------------------------------------

public enum StreamingPixelLayout: Sendable {
    case rgba8
    case rgba16Float

    public var bitsPerComponent: Int { traits.bitsPerComponent }
    public var bytesPerPixel: Int { traits.bitsPerComponent * SIMD4<UInt8>.scalarCount / UInt8.bitWidth }
    public var ciFormat: CIFormat { traits.ciFormat }
    public var bitmapInfo: CGBitmapInfo { traits.bitmapInfo }
    var colorSpace: CGColorSpace { CGColorSpace(name: self == .rgba16Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB() }

    private var traits: (bitsPerComponent: Int, ciFormat: CIFormat, bitmapInfo: CGBitmapInfo) {
        switch self {
        case .rgba8: (8, .RGBA8, CGBitmapInfo(alpha: .premultipliedLast))
        case .rgba16Float: (16, .RGBAh, CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little))
        }
    }
}

public enum ImageEncodingRange: Sendable {
    case preserve
    case sdr
    case isoHDR
    case isoGainMap

    fileprivate var request: CFString? {
        switch self {
        case .preserve: nil
        case .sdr: kCGImageDestinationEncodeToSDR
        case .isoHDR: kCGImageDestinationEncodeToISOHDR
        case .isoGainMap: kCGImageDestinationEncodeToISOGainmap
        }
    }

    fileprivate var requiresFloat: Bool { self == .isoHDR || self == .isoGainMap }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RASTER_REVISIONS]

public enum ImageStreamExporter: Sendable {
    public enum Metadata: ~Sendable {
        case preserve
        case remove
        case replace(CGImageMetadata)
    }

    public static func export(
        _ revision: RasterRevision, to destinationURL: URL, as type: UTType? = nil, region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil,
        context: CIContext? = nil, compressionQuality: Double = 0.92, maximumStripBytes: Int = 4_194_304, range: ImageEncodingRange = .preserve, metadata: Metadata = .preserve,
        optimizeColorForSharing: Bool = true, embedThumbnail: Bool = false, auxiliaryData: [AuxiliaryImageKind: CFDictionary] = [:]
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try requireDestination(destinationURL, as: type ?? UTType(filenameExtension: destinationURL.pathExtension) ?? .png, count: 1)
        let (extent, width, height) = try revision.pixelBounds(in: region).finitePixelExtent()
        let layout = layout ?? (range.requiresFloat ? .rgba16Float : revision.layout)
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: layout.bytesPerPixel)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let targetType = type ?? UTType(filenameExtension: destinationURL.pathExtension) ?? .png
        switch (rowOverflow || totalOverflow || totalBytes <= 0, range.requiresFloat && layout == .rgba8, maximumStripBytes < bytesPerRow) {
        case (true, _, _): throw .unavailable(.bitmapContext(width: width, height: height))
        case (false, true, _): throw .unmet(.parameters)
        case (false, false, true): throw .unmet(.capacity(bytesPerRow, limit: maximumStripBytes))
        default: ()
        }
        let sourceMetadata: CGImageMetadata? =
            switch metadata {
            case .preserve: revision.metadata
            case .remove: nil
            case .replace(let supplied): supplied
            }
        let resolvedSpace = colorSpace ?? revision.outputColorSpace(for: layout)
        let renderContext = context ?? ImagingContextCache.displayP3
        let stripRows = min(height, maximumStripBytes / bytesPerRow)
        let staging = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { _ = Result { try FileManager.default.removeItem(at: staging) } }
        let file = try RenderingError.bridging(as: RenderingError.exportFailed) {
            try Data().write(to: staging, options: .withoutOverwriting)
            return try FileHandle(forWritingTo: staging)
        }
        defer { _ = Result { try file.close() } }
        try await stride(from: 0, to: height, by: stripRows).async.forEach { stripStart async throws(RenderingError) in
            let rowCount = min(stripRows, height - stripStart)
            let strip = CGRect(x: extent.minX, y: extent.maxY - CGFloat(stripStart + rowCount), width: CGFloat(width), height: CGFloat(rowCount))
            let samples = try await renderContext.samples(UInt8.self, perPixel: layout.bytesPerPixel, of: revision.image(in: strip), in: strip, format: layout.ciFormat) { destination in
                destination.colorSpace = resolvedSpace
                destination.alphaMode = .premultiplied
                destination.isFlipped = true
            }
            try RenderingError.bridging(as: RenderingError.exportFailed) { try file.write(contentsOf: samples) }
        }
        let pixels = try RenderingError.bridging(as: RenderingError.exportFailed) { try Data(contentsOf: staging, options: .alwaysMapped) }
        let image = CGDataProvider(data: pixels as CFData).flatMap { provider in
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: layout.bitsPerComponent, bitsPerPixel: layout.bytesPerPixel * 8, bytesPerRow: bytesPerRow, space: resolvedSpace,
                bitmapInfo: layout.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        let rendered: CGImage =
            switch image {
            case let image?: image
            case nil: throw .exportFailed(nil)
            }
        try withImageDestination(to: destinationURL, as: targetType, count: 1) { destination, file throws(RenderingError) in
            try destination.write(
                rendered, compressionQuality: compressionQuality, range: range, metadata: sourceMetadata, orientation: .up, optimizeColorForSharing: optimizeColorForSharing,
                embedThumbnail: embedThumbnail, auxiliaryData: auxiliaryData
            ) { CGImageSourceCreateWithURL(file as CFURL, nil) }
        }
    }
}

extension RasterRevision {
    @concurrent public func preview(maximumPixelDimension: Int, in region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil) async throws(RenderingError) -> CGImage
    {
        try RenderingError.checkCancellation()
        let (image, _, _) = try image(in: region).fitted(longestSide: maximumPixelDimension)
        let layout = layout ?? self.layout
        return try await ImagingContextCache.displayP3.cgImage(
            of: image, in: image.extent, format: layout.ciFormat, colorSpace: colorSpace ?? outputColorSpace(for: layout), calculatesHDRStats: layout == .rgba16Float)
    }

    fileprivate func outputColorSpace(for layout: StreamingPixelLayout) -> CGColorSpace {
        switch (colorSpace, layout) {
        case (let source?, .rgba8) where source.model == .rgb: CGColorSpaceCreateCopyWithStandardRange(source)
        case (let source?, .rgba16Float) where source.model == .rgb: CGColorSpaceCreateExtendedLinearized(source) ?? layout.colorSpace
        default: layout.colorSpace
        }
    }
}

// --- [IMAGE_DESTINATIONS]

private func requireDestination(_ url: URL, as type: UTType, count: Int) throws(RenderingError) {
    switch (url.isFileURL, count > 0, supportedImageTypes.contains(type.identifier)) {
    case (true, true, true): ()
    default: throw .exportFailed(nil)
    }
}

func withImageDestination(to url: URL, as type: UTType, count: Int, options: CFDictionary? = nil, _ write: (CGImageDestination, URL) throws(RenderingError) -> Void) throws(RenderingError) {
    let manager = FileManager.default
    try RenderingError.checkCancellation()
    try requireDestination(url, as: type, count: count)
    let staging = try RenderingError.bridging(as: RenderingError.exportFailed, { try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) })
    defer { _ = Result { try manager.removeItem(at: staging) } }
    let file = staging.appending(path: url.lastPathComponent)
    switch CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, count, options) {
    case let destination?: try write(destination, file)
    case nil: throw .exportFailed(nil)
    }
    try RenderingError.checkCancellation()
    let paths = (FilePath(file), FilePath(url))
    switch paths {
    case (let source?, let destination?):
        let error: Errno? = unsafe source.withPlatformString { sourcePath in
            unsafe destination.withPlatformString { destinationPath in unsafe Darwin.rename(sourcePath, destinationPath) == 0 ? nil : Errno(rawValue: errno) }
        }
        switch error {
        case let error?: throw .exportFailed(error as NSError)
        case nil: ()
        }
    default: throw .exportFailed(nil)
    }
}

extension CGImage {
    public func encodedData(
        as type: UTType = .png, compressionQuality: Double = 0.92, range: ImageEncodingRange = .preserve, metadata: CGImageMetadata? = nil, optimizeColorForSharing: Bool = true,
        embedThumbnail: Bool = false, auxiliaryData: [AuxiliaryImageKind: CFDictionary] = [:]
    ) throws(RenderingError) -> Data {
        let encoded = NSMutableData()
        switch supportedImageTypes.contains(type.identifier) ? CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) : nil {
        case let destination?:
            try destination.write(
                self, compressionQuality: compressionQuality, range: range, metadata: metadata, orientation: nil, optimizeColorForSharing: optimizeColorForSharing, embedThumbnail: embedThumbnail,
                auxiliaryData: auxiliaryData
            ) { CGImageSourceCreateWithData(encoded as Data as CFData, nil) }
            return encoded as Data
        case nil: throw .exportFailed(nil)
        }
    }
}

extension CGImageDestination {
    fileprivate func write(
        _ image: CGImage, compressionQuality: Double, range: ImageEncodingRange, metadata: CGImageMetadata?, orientation: CGImagePropertyOrientation?, optimizeColorForSharing: Bool,
        embedThumbnail: Bool, auxiliaryData: [AuxiliaryImageKind: CFDictionary], reopen: () -> CGImageSource?
    ) throws(RenderingError) {
        let hasGainMap = auxiliaryData[.hdrGainMap] != nil || auxiliaryData[.isoGainMap] != nil
        switch (range, hasGainMap) {
        case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .unmet(.gainRange)
        default: ()
        }
        let adjustedMetadata = metadata.flatMap(CGImageMetadataCreateMutableCopy).map { metadata in
            switch orientation {
            case let value?: _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, NSNumber(value: value.rawValue))
            case nil: ()
            }
            _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, NSNumber(value: image.width))
            _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, NSNumber(value: image.height))
            let tiff = kCGImageMetadataPrefixTIFF as String
            [("\(tiff):ImageWidth", image.width), ("\(tiff):ImageLength", image.height)].forEach { path, value in
                let path = path as CFString
                switch CGImageMetadataCopyTagWithPath(metadata, nil, path) {
                case .some: _ = CGImageMetadataSetValueWithPath(metadata, nil, path, NSNumber(value: value))
                case nil: ()
                }
            }
            return metadata
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(compressionQuality, 0), 1), kCGImageDestinationOptimizeColorForSharing: optimizeColorForSharing]
        properties[kCGImageDestinationEncodeRequest] = range.request
        properties[kCGImageDestinationEmbedThumbnail] = embedThumbnail ? true : nil
        properties[kCGImagePropertyOrientation] = adjustedMetadata == nil ? nil : orientation?.rawValue
        CGImageDestinationAddImageAndMetadata(self, image, adjustedMetadata, properties as CFDictionary)
        let auxiliaryImages = auxiliaryData.sorted { lhs, rhs in (lhs.key.identifier as String) < (rhs.key.identifier as String) }
        auxiliaryImages.forEach { kind, data in CGImageDestinationAddAuxiliaryDataInfo(self, kind.identifier, data) }
        try finish()
        switch auxiliaryImages.isEmpty ? nil : reopen() {
        case let source?:
            let index = CGImageSourceGetPrimaryImageIndex(source)
            switch auxiliaryImages.first(where: { kind, _ in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind.identifier) == nil }) {
            case (let kind, _)?: throw .auxiliaryDataRejected(kind)
            case nil: ()
            }
        case nil where auxiliaryImages.isEmpty: ()
        case nil: throw .exportFailed(nil)
        }
    }

    func finish() throws(RenderingError) {
        switch CGImageDestinationFinalize(self) {
        case true: ()
        case false: throw .exportFailed(nil)
        }
    }
}
