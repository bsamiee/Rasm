public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
public import CoreMedia
internal import CoreVideo
internal import Desktop
internal import Encoding
internal import Foundation
@unsafe @preconcurrency public import IOSurface
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization
internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

public struct ScreenFrameInfo: Sendable {
    public let status: SCFrameStatus
    public let screenRect: CGRect?
    public let contentRect: CGRect?
    public let scaleFactor: CGFloat?
    public let contentScale: CGFloat?
    public let displayTime: UInt64?
    public let dirtyRects: [CGRect]

    public init?(_ sample: CMSampleBuffer) {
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

public struct StreamedWindowFrame: Sendable {
    public enum Scope: Sendable {
        case window(CGWindowID, initialBounds: CGRect)
        case region(CGRect)

        public func bounds(for info: ScreenFrameInfo?) -> CGRect {
            switch self {
            case .window(_, let initialBounds): info?.screenRect ?? initialBounds
            case .region(let bounds): bounds
            }
        }
    }

    public final class Copier: Sendable {
        private struct Tools {
            let attributes: CVPixelBufferCreationAttributes
            let pool: CVMutablePixelBuffer.Pool
            let session: VTPixelTransferSession

            init(for attributes: CVPixelBufferCreationAttributes, reusing held: Self?) throws(any Error) {
                switch held {
                case let held? where held.attributes == attributes: self = held
                case .some, nil:
                    self.attributes = attributes
                    pool = try CVMutablePixelBuffer.Pool(pixelBufferAttributes: attributes)
                    session = try held?.session ?? Self.makeSession()
                }
            }

            private static func makeSession() throws(any Error) -> VTPixelTransferSession {
                var session: VTPixelTransferSession?
                let status = unsafe VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
                return switch session {
                case let session?: session
                case nil: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }

            func copy(_ source: CVReadOnlyPixelBuffer) throws(any Error) -> CVReadOnlyPixelBuffer {
                let copy = try pool.makeMutablePixelBuffer()
                let status = source.withUnsafeBuffer { source in
                    copy.withUnsafeBuffer { target in
                        CVBufferRemoveAllAttachments(target)
                        CVBufferSetAttachments(target, CVBufferCopyAttachments(source, .shouldNotPropagate) ?? [:] as CFDictionary, .shouldNotPropagate)
                        return VTPixelTransferSessionTransferImage(session, from: source, to: target)
                    }
                }
                return switch status {
                case noErr: CVReadOnlyPixelBuffer(copy)
                default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }
        }

        private let tools = Mutex<Tools?>(nil)

        public init() {}

        fileprivate func copy(_ source: CVReadOnlyPixelBuffer) throws(any Error) -> CVReadOnlyPixelBuffer {
            let format = source.withUnsafeBuffer { buffer in CVPixelBufferGetPixelFormatType(buffer) }
            var attributes = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: format), size: source.size, compatibility: .metalTexture)
            attributes.backing = .ioSurface
            return try tools.withLock { [attributes] held in
                let current = try Tools(for: attributes, reusing: held)
                held = current
                return try current.copy(source)
            }
        }
    }

    public let scope: Scope
    public let info: ScreenFrameInfo
    private let copier: Copier
    private let pixels: CVReadOnlyPixelBuffer

    private init(scope: Scope, info: ScreenFrameInfo, pixels: CVReadOnlyPixelBuffer, copier: Copier) { (self.scope, self.info, self.pixels, self.copier) = (scope, info, pixels, copier) }

    public init(_ sample: CMSampleBuffer, info: ScreenFrameInfo, scope: Scope, copier: Copier = Copier()) throws(WindowServerError) {
        switch sample.isValid && sample.dataReadiness == .ready ? sample.imageBuffer : nil {
        case let source? where scope.bounds(for: info).isFiniteNonEmpty:
            nonisolated(unsafe) let pixels = source
            self.init(scope: scope, info: info, pixels: unsafe CVReadOnlyPixelBuffer(unsafeBuffer: pixels), copier: copier)
        case .some: throw WindowServerError(CGError.illegalArgument)
        case nil: throw WindowServerError.absent
        }
    }

    public func detached() throws(WindowServerError) -> Self { Self(scope: scope, info: info, pixels: try WindowServerError.catching { try copier.copy(pixels) }, copier: copier) }

    public var surface: IOSurfaceRef? { pixels.withUnsafeBuffer { buffer in unsafe CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() } }

    public var bounds: CGRect { scope.bounds(for: info) }

    public var contentPixels: CGRect { contentPixels(in: CGRect(origin: .zero, size: CGSize(pixels.size))) }

    public var image: CIImage {
        let raster = pixels.withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
        let content = contentPixels(in: raster.extent)
        let crop = CGRect(x: content.minX, y: raster.extent.maxY - content.maxY, width: content.width, height: content.height)
        return crop == raster.extent ? raster : raster.cropped(to: crop)
    }

    public var dirtyBounds: CGRect? {
        let region = bounds
        let content = contentPixels
        let placing = CGAffineTransform(translationX: region.minX, y: region.minY).scaledBy(x: region.width / content.width, y: region.height / content.height).translatedBy(
            x: -content.minX, y: -content.minY)
        let dirty = info.dirtyRects.map { $0.applying(placing).intersection(region) }.reduce(CGRect.null) { joint, rect in joint.union(rect) }
        return dirty.isFiniteNonEmpty ? dirty : nil
    }

    private func contentPixels(in extent: CGRect) -> CGRect {
        let density = info.scaleFactor ?? 1
        let region = info.contentRect?.applying(CGAffineTransform(scaleX: density, y: density)).integral.intersection(extent)
        return region.flatMap { $0.isFiniteNonEmpty ? $0 : nil } ?? extent
    }
}
