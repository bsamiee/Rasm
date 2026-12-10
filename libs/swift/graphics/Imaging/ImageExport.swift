public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
import Darwin
public import Foundation
import ImageIO
import System
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public enum StreamingPixelLayout: Sendable {
    case rgba8
    case rgba16Float

    public var stripRowLimit: Int {
        switch self {
            case .rgba8: 512
            case .rgba16Float: 256
        }
    }

    public var bitsPerComponent: Int {
        switch self {
            case .rgba8: 8
            case .rgba16Float: 16
        }
    }

    public var bytesPerPixel: Int {
        switch self {
            case .rgba8: 4
            case .rgba16Float: 8
        }
    }

    public var ciFormat: CIFormat {
        switch self {
            case .rgba8: .RGBA8
            case .rgba16Float: .RGBAh
        }
    }

    public var bitmapInfo: CGBitmapInfo {
        switch self {
            case .rgba8:
                CGBitmapInfo(alpha: .premultipliedLast)
            case .rgba16Float:
                CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little)
        }
    }
}

@safe
private final class MappedStagingRegion {
    @unsafe private let baseAddress: UnsafeMutableRawPointer
    private let byteCount: Int

    init(byteCount: Int) throws(ImagingError) {
        let fileName = "rasm-imaging-\(UUID().uuidString).bin"
        let path = FilePath(NSTemporaryDirectory()).appending(fileName)
        do {
            let descriptor = try FileDescriptor.open(
                path,
                .readWrite,
                options: [.create, .exclusiveCreate, .closeOnExec],
                permissions: .ownerReadWrite,
            )
            let pointer = try unsafe descriptor.closeAfter {
                guard unsafe path.withPlatformString({ pointer in unsafe Darwin.unlink(pointer) }) == 0 else {
                    throw Errno(rawValue: errno)
                }
                try descriptor.resize(to: Int64(byteCount))
                guard let pointer = unsafe mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor.rawValue, 0), unsafe pointer != MAP_FAILED else {
                    throw Errno(rawValue: errno)
                }
                return unsafe pointer
            }
            unsafe self.baseAddress = pointer
            self.byteCount = byteCount
        } catch {
            throw ImagingError(subject: fileName, reason: .exportFailed(error as NSError))
        }
    }

    deinit {
        unsafe munmap(baseAddress, byteCount)
    }

    func renderStrip(
        _ image: CIImage,
        using context: CIContext,
        byteOffset: Int,
        bytesPerRow: Int,
        bounds: CGRect,
        format: CIFormat,
        colorSpace: CGColorSpace,
    ) {
        let destinationPointer = unsafe baseAddress.advanced(by: byteOffset)
        unsafe context.render(
            image,
            toBitmap: destinationPointer,
            rowBytes: bytesPerRow,
            bounds: bounds,
            format: format,
            colorSpace: colorSpace,
        )
    }

    func makeCGImage(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        layout: StreamingPixelLayout,
        colorSpace: CGColorSpace,
    ) -> CGImage? {
        let retained = unsafe Unmanaged.passRetained(self)
        guard
            let provider = unsafe CGDataProvider(
                dataInfo: retained.toOpaque(),
                data: baseAddress,
                size: byteCount,
                releaseData: { info, _, _ in
                    _ = unsafe info.map { pointer in unsafe Unmanaged<MappedStagingRegion>.fromOpaque(pointer).release() }
                },
            )
        else {
            unsafe retained.release()
            return nil
        }
        return unsafe CGImage(
            width: width,
            height: height,
            bitsPerComponent: layout.bitsPerComponent,
            bitsPerPixel: layout.bytesPerPixel * 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: layout.bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum ImageStreamExporter: Sendable {
    public static func export(
        _ image: CIImage,
        to destinationURL: URL,
        layout: StreamingPixelLayout = .rgba8,
        colorSpace: CGColorSpace? = nil,
        context: CIContext? = nil,
        compressionQuality: Double = 0.92,
    ) throws(ImagingError) {
        let subject = destinationURL.lastPathComponent.isEmpty ? destinationURL.absoluteString : destinationURL.lastPathComponent
        guard destinationURL.isFileURL else {
            throw ImagingError(subject: subject, reason: .exportFailed(nil))
        }
        let (extent, width, height) = try image.extent.finitePixelExtent(subject: subject)
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: layout.bytesPerPixel)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !totalOverflow, totalBytes > 0 else {
            throw ImagingError(subject: subject, reason: .invalidDimension(width: width, height: height))
        }
        let targetType = UTType(filenameExtension: destinationURL.pathExtension) ?? .png
        let supportedTypes = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        guard supportedTypes.contains(targetType.identifier) else {
            throw ImagingError(subject: targetType.identifier, reason: .exportFailed(nil))
        }
        let resolvedSpace =
            colorSpace
            ?? CGColorSpace(name: layout == .rgba16Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let renderContext = context ?? ImagingContextCache.sharedContext
        let staging = try MappedStagingRegion(byteCount: totalBytes)
        let stripRows = layout.stripRowLimit

        for stripStart in stride(from: 0, to: height, by: stripRows) {
            let rowCount = min(stripRows, height - stripStart)
            let yOrigin = extent.maxY - CGFloat(stripStart + rowCount)
            let stripRect = CGRect(x: extent.minX, y: yOrigin, width: CGFloat(width), height: CGFloat(rowCount))
            staging.renderStrip(
                image,
                using: renderContext,
                byteOffset: stripStart * bytesPerRow,
                bytesPerRow: bytesPerRow,
                bounds: stripRect,
                format: layout.ciFormat,
                colorSpace: resolvedSpace,
            )
        }

        guard
            let cgImage = staging.makeCGImage(
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                layout: layout,
                colorSpace: resolvedSpace,
            ),
            let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, targetType.identifier as CFString, 1, nil)
        else {
            throw ImagingError(subject: subject, reason: .exportFailed(nil))
        }
        try destination.write(cgImage, compressionQuality: compressionQuality, subject: subject)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    public func encodedData(as type: UTType = .png, compressionQuality: Double = 0.92) throws(ImagingError) -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) else {
            throw ImagingError(subject: type.identifier, reason: .exportFailed(nil))
        }
        try destination.write(self, compressionQuality: compressionQuality, subject: "\(type.identifier) \(width)x\(height)")
        return encoded as Data
    }
}

extension CGImageDestination {
    fileprivate func write(_ image: CGImage, compressionQuality: Double, subject: String) throws(ImagingError) {
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(compressionQuality, 0), 1),
            kCGImageDestinationOptimizeColorForSharing: true,
        ]
        CGImageDestinationAddImage(self, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(self) else {
            throw ImagingError(subject: subject, reason: .exportFailed(nil))
        }
    }
}
