internal import CasePathsCore
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
public import CoreMedia
internal import CoreVideo
internal import Desktop
internal import Encoding
internal import Foundation
@unsafe @preconcurrency public import IOSurface
public import ImageIO
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization
internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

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

            func invalidate() { VTPixelTransferSessionInvalidate(session) }

            func copy(_ source: CVReadOnlyPixelBuffer) throws(any Error) -> CVReadOnlyPixelBuffer {
                let copy = try pool.makeMutablePixelBuffer()
                let status = source.withUnsafeBuffer { source in
                    copy.withUnsafeBuffer { target in
                        CVBufferRemoveAllAttachments(target)
                        let status = VTPixelTransferSessionTransferImage(session, from: source, to: target)
                        let local = status == noErr ? CVBufferCopyAttachments(source, .shouldNotPropagate) as? [String: AnyObject] : nil
                        local?.lazy.filter { !CVBufferHasAttachment(target, $0.key as CFString) }.forEach { key, value in CVBufferSetAttachment(target, key as CFString, value, .shouldNotPropagate) }
                        return status
                    }
                }
                return switch status {
                case noErr: CVReadOnlyPixelBuffer(copy)
                default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }

            private static func makeSession() throws(any Error) -> VTPixelTransferSession {
                var session: VTPixelTransferSession?
                let status = unsafe VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
                return switch session {
                case let session? where status == noErr: session
                default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }
        }

        private let tools = Mutex(Disconnected<Tools?>(nil))

        public init() {}

        deinit { tools.withLock { $0.exchange(newValue: nil) }?.invalidate() }

        fileprivate func copy(_ source: CVReadOnlyPixelBuffer) throws(any Error) -> CVReadOnlyPixelBuffer {
            var attributes = CVPixelBufferCreationAttributes(pixelFormatType: source.pixelFormatType, size: source.size, compatibility: .metalTexture)
            attributes.backing = .ioSurface
            return try tools.withLock { [attributes] storage in
                try storage.withValue { held in
                    let current = try Tools(for: attributes, reusing: held)
                    held = current
                    return try current.copy(source)
                }
            }
        }
    }

    public let scope: Scope
    public let info: ScreenFrameInfo
    public let contentPixels: CGRect
    private let copier: Copier?
    private let pixels: CVReadOnlyPixelBuffer

    public init(_ sample: CMSampleBuffer, info: ScreenFrameInfo, scope: Scope, copier: Copier = Copier()) throws(WindowServerError) {
        nonisolated(unsafe) let pixels = try WindowServerError.require(sample.isValid && sample.dataReadiness == .ready ? sample.imageBuffer : nil, or: .absent)
        try self.init(scope: scope, info: info, pixels: unsafe CVReadOnlyPixelBuffer(unsafeBuffer: pixels), copier: copier)
    }

    private init(scope: Scope, info: ScreenFrameInfo, pixels: CVReadOnlyPixelBuffer, copier: Copier? = nil) throws(WindowServerError) {
        let extent = CGRect(origin: .zero, size: CGSize(pixels.size))
        let density = info.scaleFactor ?? 1
        let content = info.contentRect?.applying(CGAffineTransform(scaleX: density, y: density)) ?? extent
        try WindowServerError.require(content.isFiniteNonEmpty, .init(CGError.illegalArgument))
        contentPixels = content.integral.intersection(extent)
        (self.scope, self.info, self.pixels, self.copier) = (scope, info, pixels, copier)
        try WindowServerError.require(contentPixels.isFiniteNonEmpty && bounds.isFiniteNonEmpty, .init(CGError.illegalArgument))
    }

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
        let visible = info.dirtyRects.reduce(CGRect.null) { joint, rect in joint.union(rect.intersection(content)) }
        let scale = CGAffineTransform(scaleX: region.width / content.width, y: region.height / content.height)
        let dirty = visible.offsetBy(dx: -content.minX, dy: -content.minY).applying(scale).offsetBy(dx: region.minX, dy: region.minY).intersection(region)
        return dirty.isFiniteNonEmpty ? dirty : nil
    }

    public func detached() throws(WindowServerError) -> Self { try Self(scope: scope, info: info, pixels: WindowServerError.catching { try (copier ?? Copier()).copy(pixels) }) }
}

public struct ScreenFrameInfo: Sendable {
    public let status: SCFrameStatus
    public let screenRect: CGRect?
    public let contentRect: CGRect?
    public let scaleFactor: CGFloat?
    public let contentScale: CGFloat?
    public let videoOrientation: CGImagePropertyOrientation?
    public let displayTime: UInt64?
    public let dirtyRects: [CGRect]

    public init?(_ sample: CMSampleBuffer, clock: CMClock? = nil) {
        let attachments = sample.sampleAttachments.first
        func value(_ key: SCStreamFrameInfo) -> Any? { attachments?[.init(rawValue: key.rawValue as CFString)] }
        func number(_ key: SCStreamFrameInfo) -> JSONValue? { (value(key) as? NSNumber).map { JSONValue($0) } }
        func integer<Value: BinaryInteger>(_ key: SCStreamFrameInfo) -> Value? { number(key)?.integer.flatMap { Value(exactly: $0) } }
        func scale(_ key: SCStreamFrameInfo) -> CGFloat? {
            let factor = CGFloat(number(key)?.double ?? 0)
            return factor.isFinite && factor > 0 ? factor : nil
        }
        let content = value(.contentRect)
        let area = Self.rect(content)
        switch (integer(.status).flatMap(SCFrameStatus.init(rawValue:)), content, area) {
        case (nil, _, _), (.complete?, .some, nil), (.started?, .some, nil): return nil
        case (let status?, _, _): self.status = status
        }
        screenRect = Self.rect(value(.screenRect))
        contentRect = area
        scaleFactor = scale(.scaleFactor)
        contentScale = scale(.contentScale)
        videoOrientation = integer(.videoOrientation).flatMap(CGImagePropertyOrientation.init(rawValue:))
        let shownAt: UInt64? = integer(.displayTime)
        displayTime =
            switch shownAt {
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
