public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Darwin
public import Errors
public import Foundation
internal import ImageIO
internal import System
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public enum StreamingPixelLayout: Sendable {
    case rgba8
    case rgba16Float

    public var stripRowLimit: Int { traits.stripRowLimit }
    public var bitsPerComponent: Int { traits.bitsPerComponent }
    public var bytesPerPixel: Int { traits.bitsPerComponent * SIMD4<UInt8>.scalarCount / UInt8.bitWidth }
    public var ciFormat: CIFormat { traits.ciFormat }
    public var bitmapInfo: CGBitmapInfo { traits.bitmapInfo }

    private var traits: (stripRowLimit: Int, bitsPerComponent: Int, ciFormat: CIFormat, bitmapInfo: CGBitmapInfo) {
        switch self {
            case .rgba8:
                (512, 8, .RGBA8, CGBitmapInfo(alpha: .premultipliedLast))
            case .rgba16Float:
                (256, 16, .RGBAh, CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little))
        }
    }
}

@safe
private final class MappedStagingRegion {
    @unsafe private let baseAddress: UnsafeMutableRawPointer
    private let byteCount: Int

    init(byteCount: Int) throws(DomainError<ImagingReason>) {
        let fileName = "imaging-export-\(UUID().uuidString).bin"
        let directory = URL.temporaryDirectory
        let path = (FilePath(directory) ?? FilePath(directory.path(percentEncoded: false))).appending(fileName)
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
            throw DomainError<ImagingReason>(subject: fileName, reason: .exportFailed(error as NSError))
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
    ) throws(DomainError<ImagingReason>) {
        let destinationPointer = unsafe baseAddress.advanced(by: byteOffset)
        let destination = unsafe CIRenderDestination(
            bitmapData: destinationPointer,
            width: Int(bounds.width),
            height: Int(bounds.height),
            bytesPerRow: bytesPerRow,
            format: format,
        )
        destination.colorSpace = colorSpace
        destination.alphaMode = .premultiplied
        destination.isFlipped = true
        do {
            let task = try context.startTask(toRender: image, from: bounds, to: destination, at: .zero)
            _ = try task.waitUntilCompleted()
        } catch {
            throw DomainError<ImagingReason>(subject: "ImageExport", reason: .renderFailed(error as NSError))
        }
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
    private static let supportedTypeIdentifiers = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])

    public static func export(
        _ image: CIImage,
        to destinationURL: URL,
        layout: StreamingPixelLayout = .rgba8,
        colorSpace: CGColorSpace? = nil,
        context: CIContext? = nil,
        compressionQuality: Double = 0.92,
    ) throws(DomainError<ImagingReason>) {
        let subject = destinationURL.lastPathComponent.isEmpty ? destinationURL.absoluteString : destinationURL.lastPathComponent
        guard destinationURL.isFileURL else {
            throw DomainError<ImagingReason>(subject: subject, reason: .exportFailed(nil))
        }
        let (extent, width, height) = try image.extent.finitePixelExtent(subject: subject)
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: layout.bytesPerPixel)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !totalOverflow, totalBytes > 0 else {
            throw DomainError<ImagingReason>(subject: subject, reason: .invalidInput("unrepresentable image storage for \(width)x\(height) pixels"))
        }
        let targetType = UTType(filenameExtension: destinationURL.pathExtension) ?? .png
        guard supportedTypeIdentifiers.contains(targetType.identifier) else {
            throw DomainError<ImagingReason>(subject: targetType.identifier, reason: .exportFailed(nil))
        }
        let resolvedSpace =
            colorSpace
            ?? CGColorSpace(name: layout == .rgba16Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let renderContext = context ?? ImagingContextCache.displayP3
        let staging = try MappedStagingRegion(byteCount: totalBytes)
        let stripRows = layout.stripRowLimit

        for stripStart in stride(from: 0, to: height, by: stripRows) {
            let rowCount = min(stripRows, height - stripStart)
            let yOrigin = extent.maxY - CGFloat(stripStart + rowCount)
            let stripRect = CGRect(x: extent.minX, y: yOrigin, width: CGFloat(width), height: CGFloat(rowCount))
            try staging.renderStrip(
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
            throw DomainError<ImagingReason>(subject: subject, reason: .exportFailed(nil))
        }
        try destination.write(cgImage, compressionQuality: compressionQuality, subject: subject)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    public func encodedData(as type: UTType = .png, compressionQuality: Double = 0.92) throws(DomainError<ImagingReason>) -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil) else {
            throw DomainError<ImagingReason>(subject: type.identifier, reason: .exportFailed(nil))
        }
        try destination.write(self, compressionQuality: compressionQuality, subject: "\(type.identifier) \(width)x\(height)")
        return encoded as Data
    }
}

extension CGImageDestination {
    fileprivate func write(_ image: CGImage, compressionQuality: Double, subject: String) throws(DomainError<ImagingReason>) {
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(compressionQuality, 0), 1),
            kCGImageDestinationOptimizeColorForSharing: true,
        ]
        CGImageDestinationAddImage(self, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(self) else {
            throw DomainError<ImagingReason>(subject: subject, reason: .exportFailed(nil))
        }
    }
}
