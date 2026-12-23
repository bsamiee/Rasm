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

@safe private final class MappedStagingRegion {
    @unsafe private let baseAddress: UnsafeMutableRawPointer
    private let byteCount: Int

    private init(baseAddress: UnsafeMutableRawPointer, byteCount: Int) {
        unsafe self.baseAddress = baseAddress
        self.byteCount = byteCount
    }

    static func make(byteCount: Int) throws(RenderingError) -> MappedStagingRegion {
        try RenderingError.bridging(
            as: RenderingError.Reason.exportFailed,
            {
                switch unsafe Darwin.tmpfile() {
                case nil: throw Errno(rawValue: errno)
                case let file?:
                    defer { unsafe Darwin.fclose(file) }
                    let descriptor = unsafe Darwin.fileno(file)
                    var allocation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: Int64(byteCount), fst_bytesalloc: 0)
                    let reserved = descriptor >= 0 && Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 && (unsafe Darwin.fcntl(descriptor, F_PREALLOCATE, &allocation)) == 0
                    let handle: FileDescriptor =
                        switch reserved {
                        case true: FileDescriptor(rawValue: descriptor)
                        case false: throw Errno(rawValue: errno)
                        }
                    try handle.resize(to: Int64(byteCount))
                    switch unsafe mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, handle.rawValue, 0) {
                    case let address? where unsafe address != MAP_FAILED: return unsafe MappedStagingRegion(baseAddress: address, byteCount: byteCount)
                    default: throw Errno(rawValue: errno)
                    }
                }
            })
    }

    deinit { unsafe munmap(baseAddress, byteCount) }

    func renderStrip(_ image: CIImage, using context: CIContext, byteOffset: Int, bytesPerRow: Int, bounds: CGRect, format: CIFormat, colorSpace: CGColorSpace) throws(RenderingError) {
        let destinationPointer = unsafe baseAddress.advanced(by: byteOffset)
        let destination = unsafe CIRenderDestination(bitmapData: destinationPointer, width: Int(bounds.width), height: Int(bounds.height), bytesPerRow: bytesPerRow, format: format)
        destination.colorSpace = colorSpace
        destination.alphaMode = .premultiplied
        destination.isFlipped = true
        _ = try RenderingError.bridging(as: RenderingError.Reason.renderFailed, { try context.startTask(toRender: image, from: bounds, to: destination, at: .zero).waitUntilCompleted() })
    }

    func makeCGImage(width: Int, height: Int, bytesPerRow: Int, layout: StreamingPixelLayout, colorSpace: CGColorSpace) -> CGImage? {
        let retained = unsafe Unmanaged.passRetained(self)
        let provider = unsafe CGDataProvider(
            dataInfo: retained.toOpaque(), data: baseAddress, size: byteCount,
            releaseData: { info, _, _ in
                switch unsafe info {
                case let pointer?: unsafe Unmanaged<MappedStagingRegion>.fromOpaque(pointer).release()
                case nil: ()
                }
            })
        switch provider {
        case let provider?:
            return unsafe CGImage(
                width: width, height: height, bitsPerComponent: layout.bitsPerComponent, bitsPerPixel: layout.bytesPerPixel * 8, bytesPerRow: bytesPerRow, space: colorSpace,
                bitmapInfo: layout.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        case nil:
            unsafe retained.release()
            return nil
        }
    }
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
    ) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let (extent, width, height) = try revision.pixelBounds(in: region).finitePixelExtent()
        let layout = layout ?? (range.requiresFloat ? .rgba16Float : revision.layout)
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: layout.bytesPerPixel)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let targetType = type ?? UTType(filenameExtension: destinationURL.pathExtension) ?? .png
        switch (rowOverflow || totalOverflow || totalBytes <= 0, range.requiresFloat && layout == .rgba8, maximumStripBytes < bytesPerRow) {
        case (true, _, _): throw .init(.unavailable(.bitmapContext(width: width, height: height)))
        case (false, true, _): throw .init(.unmet(.parameters))
        case (false, false, true): throw .init(.unmet(.capacity(bytesPerRow, limit: maximumStripBytes)))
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
        try withImageDestination(to: destinationURL, as: targetType, count: 1) { destination, file throws(RenderingError) in
            let staging = try MappedStagingRegion.make(byteCount: totalBytes)
            _ = try stride(from: 0, to: height, by: stripRows).map { stripStart throws(RenderingError) in
                try RenderingError.checkCancellation()
                let rowCount = min(stripRows, height - stripStart)
                let yOrigin = extent.maxY - CGFloat(stripStart + rowCount)
                let strip = CGRect(x: extent.minX, y: yOrigin, width: CGFloat(width), height: CGFloat(rowCount))
                try staging.renderStrip(
                    revision.image(in: strip), using: renderContext, byteOffset: stripStart * bytesPerRow, bytesPerRow: bytesPerRow, bounds: strip, format: layout.ciFormat, colorSpace: resolvedSpace)
            }
            try RenderingError.checkCancellation()
            switch staging.makeCGImage(width: width, height: height, bytesPerRow: bytesPerRow, layout: layout, colorSpace: resolvedSpace) {
            case let cgImage?:
                try destination.write(
                    cgImage, compressionQuality: compressionQuality, range: range, metadata: sourceMetadata, orientation: .up, optimizeColorForSharing: optimizeColorForSharing,
                    embedThumbnail: embedThumbnail, auxiliaryData: auxiliaryData
                ) { CGImageSourceCreateWithURL(file as CFURL, nil) }
            case nil: throw .init(.exportFailed(nil))
            }
        }
    }
}

extension RasterRevision {
    @concurrent public func preview(maximumPixelDimension: Int, in region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil) async throws(RenderingError) -> CGImage
    {
        try RenderingError.checkCancellation()
        let (image, _, _) = try image(in: region).fitted(longestSide: maximumPixelDimension)
        let layout = layout ?? self.layout
        let rendered = ImagingContextCache.displayP3.createCGImage(
            image, from: image.extent, format: layout.ciFormat, colorSpace: colorSpace ?? outputColorSpace(for: layout), deferred: false, calculateHDRStats: layout == .rgba16Float)
        try RenderingError.checkCancellation()
        return switch rendered {
        case let preview?: preview
        case nil: throw .init(.renderFailed(nil))
        }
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

func withImageDestination(to url: URL, as type: UTType, count: Int, options: CFDictionary? = nil, _ write: (CGImageDestination, URL) throws(RenderingError) -> Void) throws(RenderingError) {
    let manager = FileManager.default
    try RenderingError.checkCancellation()
    switch (url.isFileURL, count > 0, supportedImageTypes.contains(type.identifier)) {
    case (true, true, true): ()
    default: throw .init(.exportFailed(nil))
    }
    let staging = try RenderingError.bridging(as: RenderingError.Reason.exportFailed, { try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true) })
    defer { _ = Result { try manager.removeItem(at: staging) } }
    let file = staging.appending(path: url.lastPathComponent)
    switch CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, count, options) {
    case let destination?: try write(destination, file)
    case nil: throw .init(.exportFailed(nil))
    }
    try RenderingError.checkCancellation()
    let paths = (FilePath(file), FilePath(url))
    switch paths {
    case (let source?, let destination?):
        let error: Errno? = unsafe source.withPlatformString { sourcePath in
            unsafe destination.withPlatformString { destinationPath in unsafe Darwin.rename(sourcePath, destinationPath) == 0 ? nil : Errno(rawValue: errno) }
        }
        switch error {
        case let error?: throw .init(.exportFailed(error as NSError))
        case nil: ()
        }
    default: throw .init(.exportFailed(nil))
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
        case nil: throw .init(.exportFailed(nil))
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
        case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .init(.unmet(.gainRange))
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
            case (let kind, _)?: throw .init(.auxiliaryDataRejected(kind))
            case nil: ()
            }
        case nil where auxiliaryImages.isEmpty: ()
        case nil: throw .init(.exportFailed(nil))
        }
    }

    func finish() throws(RenderingError) {
        switch CGImageDestinationFinalize(self) {
        case true: ()
        case false: throw .init(.exportFailed(nil))
        }
    }
}
