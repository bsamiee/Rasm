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

    public init?(_ sample: CMSampleBuffer, clock: CMClock? = nil) {
        let attachments = sample.sampleAttachments.first
        func value(_ key: SCStreamFrameInfo) -> Any? { attachments?[.init(rawValue: key.rawValue as CFString)] }
        let content = value(.contentRect)
        let area = Self.rect(content)
        switch ((value(.status) as? Int).flatMap(SCFrameStatus.init(rawValue:)), content, area) {
        case (nil, _, _), (.complete?, .some, nil), (.started?, .some, nil): return nil
        case (let status?, _, _): self.status = status
        }
        screenRect = Self.rect(value(.screenRect))
        contentRect = area
        scaleFactor = (value(.scaleFactor) as? CGFloat).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        contentScale = (value(.contentScale) as? CGFloat).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        displayTime =
            switch value(.displayTime) as? UInt64 {
            case let time? where time > 0: time
            default:
                clock.flatMap { source in
                    let stamp = sample.presentationTimeStamp
                    let host = stamp.isNumeric ? source.convertTime(stamp, to: CMClock.hostTimeClock) : .invalid
                    return host.isNumeric && host > .zero ? CMClock.convertHostTimeToSystemUnits(host) : nil
                }
            }
        let supplied = value(.dirtyRects) as? [Any] ?? []
        let decoded = supplied.compactMap(Self.rect)
        dirtyRects = decoded.count == supplied.count ? decoded : []
    }

    private static func rect(_ value: Any?) -> CGRect? {
        let rect = value as? CGRect ?? (value as? [String: Any]).flatMap { fields in CGRect(dictionaryRepresentation: fields as CFDictionary) }
        return rect.flatMap { $0.isFiniteNonEmpty ? $0 : nil }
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
    public let contentPixels: CGRect
    private let copier: Copier
    private let pixels: CVReadOnlyPixelBuffer

    private init(scope: Scope, info: ScreenFrameInfo, pixels: CVReadOnlyPixelBuffer, copier: Copier) throws(WindowServerError) {
        let extent = CGRect(origin: .zero, size: CGSize(pixels.size))
        let density = info.scaleFactor ?? 1
        contentPixels = info.contentRect?.applying(CGAffineTransform(scaleX: density, y: density)).integral.intersection(extent) ?? extent
        (self.scope, self.info, self.pixels, self.copier) = (scope, info, pixels, copier)
        try WindowServerError.check(contentPixels.isFiniteNonEmpty && bounds.isFiniteNonEmpty ? .success : .illegalArgument)
    }

    public init(_ sample: CMSampleBuffer, info: ScreenFrameInfo, scope: Scope, copier: Copier = Copier()) throws(WindowServerError) {
        switch sample.isValid && sample.dataReadiness == .ready ? sample.imageBuffer : nil {
        case let source?:
            nonisolated(unsafe) let pixels = source
            try self.init(scope: scope, info: info, pixels: unsafe CVReadOnlyPixelBuffer(unsafeBuffer: pixels), copier: copier)
        case nil: throw WindowServerError.absent
        }
    }

    public func detached() throws(WindowServerError) -> Self { try Self(scope: scope, info: info, pixels: WindowServerError.catching { try copier.copy(pixels) }, copier: copier) }

    public var surface: IOSurfaceRef? { pixels.withUnsafeBuffer { buffer in unsafe CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() } }

    public var bounds: CGRect { scope.bounds(for: info) }

    public var image: CIImage {
        let raster = pixels.withUnsafeBuffer { buffer in CIImage(cvPixelBuffer: buffer) }
        let crop = contentPixels.flippedTopLeft(in: raster.extent)
        return crop == raster.extent ? raster : raster.cropped(to: crop)
    }

    public var dirtyBounds: CGRect? {
        let region = bounds
        let content = contentPixels
        let placing = CGAffineTransform(translationX: region.minX, y: region.minY).scaledBy(x: region.width / content.width, y: region.height / content.height).translatedBy(
            x: -content.minX, y: -content.minY)
        let dirty = info.dirtyRects.reduce(CGRect.null) { joint, rect in joint.union(rect.applying(placing).intersection(region)) }
        return dirty.isFiniteNonEmpty ? dirty : nil
    }
}
