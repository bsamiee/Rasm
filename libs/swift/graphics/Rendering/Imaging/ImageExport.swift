public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Darwin
internal import Encoding
public import Foundation
public import ImageIO
internal import System
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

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

    static func make(byteCount: Int) throws(ImagingError) -> MappedStagingRegion {
        let fileName = "imaging-export-\(UUID().uuidString).bin"
        let directory = URL.temporaryDirectory
        let path = (FilePath(directory) ?? FilePath(directory.path(percentEncoded: false))).appending(fileName)
        return try ImagingError.catching(subject: fileName, as: { (error: any Error) in .exportFailed(error as NSError) }) {
            let descriptor = try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveCreate, .closeOnExec], permissions: .ownerReadWrite)
            return try descriptor.closeAfter {
                switch unsafe path.withPlatformString({ pointer in unsafe Darwin.unlink(pointer) }) {
                case 0: ()
                default: throw Errno(rawValue: errno)
                }
                var allocation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: Int64(byteCount), fst_bytesalloc: 0)
                switch unsafe Darwin.fcntl(descriptor.rawValue, F_PREALLOCATE, &allocation) {
                case 0: ()
                default: throw Errno(rawValue: errno)
                }
                try descriptor.resize(to: Int64(byteCount))
                switch unsafe mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor.rawValue, 0) {
                case let address? where unsafe address != MAP_FAILED: return unsafe MappedStagingRegion(baseAddress: address, byteCount: byteCount)
                default: throw Errno(rawValue: errno)
                }
            }
        }
    }

    deinit { unsafe munmap(baseAddress, byteCount) }

    func renderStrip(_ image: CIImage, using context: CIContext, byteOffset: Int, bytesPerRow: Int, bounds: CGRect, format: CIFormat, colorSpace: CGColorSpace) throws(ImagingError) {
        let destinationPointer = unsafe baseAddress.advanced(by: byteOffset)
        let destination = unsafe CIRenderDestination(bitmapData: destinationPointer, width: Int(bounds.width), height: Int(bounds.height), bytesPerRow: bytesPerRow, format: format)
        destination.colorSpace = colorSpace
        destination.alphaMode = .premultiplied
        destination.isFlipped = true
        _ = try ImagingError.catching(subject: "ImageExport", as: { (error: any Error) in .renderFailed(error as NSError) }) {
            try context.startTask(toRender: image, from: bounds, to: destination, at: .zero).waitUntilCompleted()
        }
    }

    func makeCGImage(width: Int, height: Int, bytesPerRow: Int, layout: StreamingPixelLayout, colorSpace: CGColorSpace) -> CGImage? {
        let retained = unsafe Unmanaged.passRetained(self)
        let provider = unsafe CGDataProvider(
            dataInfo: retained.toOpaque(), data: baseAddress, size: byteCount,
            releaseData: { info, _, _ in _ = unsafe info.map { pointer in unsafe Unmanaged<MappedStagingRegion>.fromOpaque(pointer).release() } })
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

// --- [SERVICES] ------------------------------------------------------------------------

public enum ImageStreamExporter: Sendable {
    public enum Metadata: ~Sendable {
        case preserve
        case remove
        case replace(CGImageMetadata)
    }

    public static func export(
        _ revision: RasterRevision, to destinationURL: URL, as type: UTType? = nil, region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil,
        context: CIContext? = nil, compressionQuality: Double = 0.92, maximumStripBytes: Int = 4_194_304, range: ImageEncodingRange = .preserve, metadata: Metadata = .preserve,
        optimizeColorForSharing: Bool = true, embedThumbnail: Bool = false, auxiliaryData: [CFString: CFDictionary] = [:]
    ) throws(ImagingError) {
        let subject = destinationURL.lastPathComponent.isEmpty ? destinationURL.absoluteString : destinationURL.lastPathComponent
        try checkImagingCancellation(subject: subject)
        let (extent, width, height) = try revision.pixelBounds(in: region).finitePixelExtent(subject: subject)
        let layout = layout ?? (range.requiresFloat ? .rgba16Float : revision.layout)
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: layout.bytesPerPixel)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let targetType = type ?? UTType(filenameExtension: destinationURL.pathExtension) ?? .png
        switch (rowOverflow || totalOverflow || totalBytes <= 0, range.requiresFloat && layout == .rgba8, maximumStripBytes < bytesPerRow) {
        case (true, _, _): throw .init(subject: subject, reason: .invalidInput("unrepresentable image storage for \(width)x\(height) pixels"))
        case (false, true, _): throw .init(subject: subject, reason: .invalidInput("HDR encoding requires the floating-point pixel layout"))
        case (false, false, true): throw .init(subject: subject, reason: .invalidInput("One image row exceeds the strip byte budget"))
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
        try withImageDestination(to: destinationURL, as: targetType, count: 1) { destination, file, subject throws(ImagingError) in
            let staging = try MappedStagingRegion.make(byteCount: totalBytes)
            _ = try stride(from: 0, to: height, by: stripRows).map { stripStart throws(ImagingError) in
                try checkImagingCancellation(subject: subject)
                let rowCount = min(stripRows, height - stripStart)
                let yOrigin = extent.maxY - CGFloat(stripStart + rowCount)
                let strip = CGRect(x: extent.minX, y: yOrigin, width: CGFloat(width), height: CGFloat(rowCount))
                try staging.renderStrip(
                    revision.image(in: strip), using: renderContext, byteOffset: stripStart * bytesPerRow, bytesPerRow: bytesPerRow, bounds: strip, format: layout.ciFormat, colorSpace: resolvedSpace)
            }
            try checkImagingCancellation(subject: subject)
            switch staging.makeCGImage(width: width, height: height, bytesPerRow: bytesPerRow, layout: layout, colorSpace: resolvedSpace) {
            case let cgImage?:
                try destination.write(
                    cgImage, subject: subject, compressionQuality: compressionQuality, range: range, metadata: sourceMetadata, orientation: .up, optimizeColorForSharing: optimizeColorForSharing,
                    embedThumbnail: embedThumbnail, auxiliaryData: auxiliaryData
                ) { CGImageSourceCreateWithURL(file as CFURL, nil) }
            case nil: throw .init(subject: subject, reason: .exportFailed(nil))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RasterRevision {
    @concurrent public func preview(maximumPixelDimension: Int, in region: CGRect? = nil, layout: StreamingPixelLayout? = nil, colorSpace: CGColorSpace? = nil) async throws(ImagingError) -> CGImage {
        let subject = "RasterRevision"
        switch maximumPixelDimension {
        case 1...: ()
        default: throw .init(subject: subject, reason: .invalidInput("maximum pixel dimension \(maximumPixelDimension) must be positive"))
        }
        try checkImagingCancellation(subject: subject)
        let (bounds, width, height) = try pixelBounds(in: region).finitePixelExtent(subject: subject)
        let scale = min(1, CGFloat(maximumPixelDimension) / CGFloat(max(width, height)))
        let output = CGRect(x: 0, y: 0, width: max(1, (CGFloat(width) * scale).rounded()), height: max(1, (CGFloat(height) * scale).rounded()))
        let transform = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY).concatenating(.init(scaleX: output.width / bounds.width, y: output.height / bounds.height))
        let image = image(in: bounds).transformed(by: transform, highQualityDownsample: scale < 1)
        let layout = layout ?? self.layout
        let rendered = ImagingContextCache.displayP3.createCGImage(
            image, from: output, format: layout.ciFormat, colorSpace: colorSpace ?? outputColorSpace(for: layout), deferred: false, calculateHDRStats: layout == .rgba16Float)
        try checkImagingCancellation(subject: subject)
        return switch rendered {
        case let preview?: preview
        case nil: throw .init(subject: subject, reason: .renderFailed(nil))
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

private let supportedImageTypes = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])

func withImageDestination(to url: URL, as type: UTType, count: Int, options: CFDictionary? = nil, _ write: (CGImageDestination, URL, String) throws(ImagingError) -> Void) throws(ImagingError) {
    let subject = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
    let manager = FileManager.default
    try checkImagingCancellation(subject: subject)
    switch (url.isFileURL, count > 0, supportedImageTypes.contains(type.identifier)) {
    case (true, true, true): ()
    default: throw .init(subject: subject, reason: .exportFailed(nil))
    }
    let staging = try ImagingError.catching(subject: subject, as: { (error: any Error) in .exportFailed(error as NSError) }) {
        try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
    }
    defer { try? manager.removeItem(at: staging) }
    let file = staging.appending(path: url.lastPathComponent)
    switch CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, count, options) {
    case let destination?: try write(destination, file, subject)
    case nil: throw .init(subject: subject, reason: .exportFailed(nil))
    }
    try checkImagingCancellation(subject: subject)
    let paths = (FilePath(file), FilePath(url))
    switch paths {
    case let (source?, destination?):
        let error: Errno? = unsafe source.withPlatformString { sourcePath in
            unsafe destination.withPlatformString { destinationPath in unsafe Darwin.rename(sourcePath, destinationPath) == 0 ? nil : Errno(rawValue: errno) }
        }
        switch error {
        case let error?: throw .init(subject: subject, reason: .exportFailed(error as NSError))
        case nil: ()
        }
    default: throw .init(subject: subject, reason: .exportFailed(nil))
    }
}

extension CGImage {
    public func encodedData(
        as type: UTType = .png, compressionQuality: Double = 0.92, range: ImageEncodingRange = .preserve, metadata: CGImageMetadata? = nil, optimizeColorForSharing: Bool = true,
        embedThumbnail: Bool = false, auxiliaryData: [CFString: CFDictionary] = [:]
    ) throws(ImagingError) -> Data {
        let encoded = NSMutableData()
        switch supportedImageTypes.contains(type.identifier) ? CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) : nil {
        case let destination?:
            try destination.write(
                self, subject: "\(type.identifier) \(width)x\(height)", compressionQuality: compressionQuality, range: range, metadata: metadata, orientation: nil,
                optimizeColorForSharing: optimizeColorForSharing, embedThumbnail: embedThumbnail, auxiliaryData: auxiliaryData
            ) { CGImageSourceCreateWithData(encoded as Data as CFData, nil) }
            return encoded as Data
        case nil: throw .init(subject: type.identifier, reason: .exportFailed(nil))
        }
    }
}

extension CGImageDestination {
    fileprivate func write(
        _ image: CGImage, subject: String, compressionQuality: Double, range: ImageEncodingRange, metadata: CGImageMetadata?, orientation: CGImagePropertyOrientation?, optimizeColorForSharing: Bool,
        embedThumbnail: Bool, auxiliaryData: [CFString: CFDictionary], reopen: () -> CGImageSource?
    ) throws(ImagingError) {
        let hasGainMap = auxiliaryData[kCGImageAuxiliaryDataTypeHDRGainMap] != nil || auxiliaryData[kCGImageAuxiliaryDataTypeISOGainMap] != nil
        switch (range, hasGainMap) {
        case (.sdr, true), (.isoHDR, true), (.isoGainMap, true): throw .init(subject: subject, reason: .invalidInput("An auxiliary gain map requires the preserve range"))
        default: break
        }
        let adjustedMetadata = metadata.flatMap(CGImageMetadataCreateMutableCopy).map { metadata in
            _ = orientation.map { value in CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, NSNumber(value: value.rawValue)) }
            _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, NSNumber(value: image.width))
            _ = CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, NSNumber(value: image.height))
            let tiff = kCGImageMetadataPrefixTIFF as String
            [("\(tiff):ImageWidth", image.width), ("\(tiff):ImageLength", image.height)].forEach { path, value in
                let path = path as CFString
                switch CGImageMetadataCopyTagWithPath(metadata, nil, path) {
                case .some: _ = CGImageMetadataSetValueWithPath(metadata, nil, path, NSNumber(value: value))
                case nil: break
                }
            }
            return metadata
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(compressionQuality, 0), 1), kCGImageDestinationOptimizeColorForSharing: optimizeColorForSharing]
        properties[kCGImageDestinationEncodeRequest] = range.request
        properties[kCGImageDestinationEmbedThumbnail] = embedThumbnail ? true : nil
        properties[kCGImagePropertyOrientation] = adjustedMetadata == nil ? nil : orientation?.rawValue
        CGImageDestinationAddImageAndMetadata(self, image, adjustedMetadata, properties as CFDictionary)
        let auxiliaryImages = auxiliaryData.sorted { lhs, rhs in (lhs.key as String) < (rhs.key as String) }
        auxiliaryImages.forEach { kind, data in CGImageDestinationAddAuxiliaryDataInfo(self, kind, data) }
        try finish(subject: subject)
        switch auxiliaryImages.isEmpty ? nil : reopen() {
        case let source?:
            let index = CGImageSourceGetPrimaryImageIndex(source)
            switch auxiliaryImages.first(where: { kind, _ in CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, kind) == nil }) {
            case let (missing, _)?: throw .init(subject: subject, reason: .invalidInput("ImageIO could not embed auxiliary data of type \(missing)"))
            case nil: break
            }
        case nil where auxiliaryImages.isEmpty: break
        case nil: throw .init(subject: subject, reason: .exportFailed(nil))
        }
    }

    func finish(subject: String) throws(ImagingError) {
        switch CGImageDestinationFinalize(self) {
        case true: ()
        case false: throw .init(subject: subject, reason: .exportFailed(nil))
        }
    }
}
