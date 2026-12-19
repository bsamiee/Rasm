package import CoreGraphics
@unsafe @preconcurrency package import CoreImage
package import CoreMedia
internal import CoreVideo
internal import Desktop
internal import Encoding
internal import Foundation
@unsafe @preconcurrency package import IOSurface
@unsafe @preconcurrency package import ScreenCaptureKit
internal import Synchronization
internal import VideoToolbox

// --- [MODELS] --------------------------------------------------------------------------

package struct ScreenFrameInfo: Sendable {
    package let status: SCFrameStatus
    package let screenRect: CGRect?
    package let contentRect: CGRect?
    package let scaleFactor: CGFloat?
    package let contentScale: CGFloat?
    package let displayTime: UInt64?
    package let dirtyRects: [CGRect]

    package init?(_ sample: CMSampleBuffer) {
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        switch (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) {
        case let status?: self.status = status
        case nil: return nil
        }
        screenRect = Self.rect(info?[.screenRect])
        contentRect = Self.rect(info?[.contentRect])
        scaleFactor = (info?[.scaleFactor] as? CGFloat).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        contentScale = (info?[.contentScale] as? CGFloat).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        displayTime = info?[.displayTime] as? UInt64
        dirtyRects = (info?[.dirtyRects] as? [Any] ?? []).compactMap(Self.rect)
    }

    private static func rect(_ value: Any?) -> CGRect? {
        switch value {
        case let rect as CGRect: rect.isFiniteNonEmpty ? rect : nil
        case let value as NSValue: value.rectValue.isFiniteNonEmpty ? value.rectValue : nil
        case let fields as [String: Any]: CGRect(dictionaryRepresentation: fields as CFDictionary).flatMap { $0.isFiniteNonEmpty ? $0 : nil }
        default: nil
        }
    }
}

package struct StreamedWindowFrame: Sendable {
    // --- [TYPES]

    package enum Scope: Sendable {
        case window(CGWindowID, initialBounds: CGRect)
        case region(CGRect)

        package func bounds(for info: ScreenFrameInfo?) -> CGRect {
            switch self {
            case .window(_, let initialBounds): info?.screenRect ?? initialBounds
            case .region(let bounds): bounds
            }
        }
    }

    // --- [STATE]

    package let scope: Scope
    package let info: ScreenFrameInfo?
    private enum Backing: Sendable {
        case surface(IOSurfaceRef)
        case pixels(CVReadOnlyPixelBuffer)
    }
    private let backing: Backing

    package var surface: IOSurfaceRef? {
        switch backing {
        case .surface(let surface): surface
        case .pixels(let pixels): pixels.withUnsafeBuffer { buffer in unsafe CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() }
        }
    }

    package var bounds: CGRect { scope.bounds(for: info) }

    private func contentPixels(in extent: CGRect) -> CGRect {
        let density = info?.scaleFactor ?? 1
        let region = info?.contentRect?.applying(CGAffineTransform(scaleX: density, y: density)).integral.intersection(extent)
        return region.flatMap { $0.isFiniteNonEmpty ? $0 : nil } ?? extent
    }

    package var image: CIImage {
        let raster =
            switch backing {
            case .surface(let surface): CIImage(ioSurface: surface)
            case .pixels(let pixels): pixels.withUnsafeBuffer { CIImage(cvPixelBuffer: $0) }
            }
        let content = contentPixels(in: raster.extent)
        let crop = CGRect(x: content.minX, y: raster.extent.maxY - content.maxY, width: content.width, height: content.height)
        return crop == raster.extent ? raster : raster.cropped(to: crop)
    }

    package var dirtyBounds: CGRect? {
        let region = bounds
        let size =
            switch backing {
            case .surface(let surface): CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
            case .pixels(let pixels): CGSize(pixels.size)
            }
        let content = contentPixels(in: CGRect(origin: .zero, size: size))
        let placing = CGAffineTransform(translationX: region.minX, y: region.minY).scaledBy(x: region.width / content.width, y: region.height / content.height).translatedBy(
            x: -content.minX, y: -content.minY)
        let dirty = (info?.dirtyRects ?? []).map { $0.applying(placing).intersection(region) }.reduce(CGRect.null) { joint, rect in joint.union(rect) }
        return dirty.isFiniteNonEmpty ? dirty : nil
    }

    // --- [INITIALIZATION]

    package init(windowID: CGWindowID, bounds: CGRect, surface: IOSurfaceRef) { (scope, info, backing) = (.window(windowID, initialBounds: bounds), nil, .surface(surface)) }

    private init(scope: Scope, info: ScreenFrameInfo, pixels: CVReadOnlyPixelBuffer) { (self.scope, self.info, backing) = (scope, info, .pixels(pixels)) }

    // --- [STREAM]

    package final class Receiver: Sendable {
        private let scope: Scope
        private let storage = Mutex<(session: VTPixelTransferSession?, pool: CVMutablePixelBuffer.Pool?)>((nil, nil))

        package init(scope: Scope) { self.scope = scope }

        deinit {
            storage.withLock { held in
                switch held.session {
                case let session?: VTPixelTransferSessionInvalidate(session)
                case nil: ()
                }
            }
        }

        package func frame(_ sample: CMSampleBuffer, info: ScreenFrameInfo) throws(WindowServerError) -> StreamedWindowFrame {
            let source =
                switch sample.isValid && sample.dataReadiness == .ready ? sample.imageBuffer : nil {
                case let buffer?: buffer
                case nil: throw WindowServerError(.absent)
                }
            try WindowServerError.check(scope.bounds(for: info).isFiniteNonEmpty ? .success : .illegalArgument)
            let size = CVImageSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
            let format = CVPixelFormatType(rawValue: CVPixelBufferGetPixelFormatType(source))
            let pixels = try WindowServerError.catching {
                try storage.withLock { held in
                    let status = unsafe held.session == nil ? VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &held.session) : noErr
                    let transfer =
                        switch (status, held.session) {
                        case (noErr, let session?): session
                        default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                        }
                    let pool: CVMutablePixelBuffer.Pool
                    switch held.pool {
                    case let current? where current.pixelBufferAttributes.size == size && current.pixelBufferAttributes.pixelFormatType == format: pool = current
                    default:
                        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: format, size: size, compatibility: .metalTexture)
                        attributes.backing = .ioSurface
                        pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes: attributes)
                        held.pool = pool
                    }
                    let destination = try pool.makeMutablePixelBuffer()
                    try destination.withUnsafeBuffer { target in
                        let copied = VTPixelTransferSessionTransferImage(transfer, from: source, to: target)
                        switch copied {
                        case noErr: CVBufferCopyAttachments(source, .shouldNotPropagate).map { CVBufferSetAttachments(target, $0, .shouldNotPropagate) }
                        default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(copied))
                        }
                    }
                    return CVReadOnlyPixelBuffer(destination)
                }
            }
            return StreamedWindowFrame(scope: scope, info: info, pixels: pixels)
        }
    }
}
