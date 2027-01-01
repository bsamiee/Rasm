internal import CasePathsCore
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
public import CoreMedia
public import CoreVideo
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
        private let transfer = Mutex(Disconnected<(pool: CVMutablePixelBuffer.Pool, session: VTPixelTransferSession)?>(nil))
        private let configuration: CVMutablePixelBuffer.Pool.Configuration
        private let allocation: CVMutablePixelBuffer.Pool.AllocationAttributes

        public init(configuration: CVMutablePixelBuffer.Pool.Configuration = .init(), allocation: CVMutablePixelBuffer.Pool.AllocationAttributes = .init()) {
            (self.configuration, self.allocation) = (configuration, allocation)
        }

        deinit {
            switch transfer.withLock({ $0.exchange(newValue: nil) }) {
            case let held?: VTPixelTransferSessionInvalidate(held.session)
            case nil: break
            }
        }

        fileprivate func copy(_ source: CVReadOnlyPixelBuffer) throws(any Error) -> CVReadOnlyPixelBuffer {
            var attributes = CVPixelBufferCreationAttributes(pixelFormatType: source.pixelFormatType, size: source.size, compatibility: .metalTexture)
            attributes.backing = .ioSurface
            let copy: CVMutablePixelBuffer = try transfer.withLock { [attributes] storage in
                try storage.withValue { held in
                    let matching = held?.pool.pixelBufferAttributes == attributes ? held?.pool : nil
                    let pool = try matching ?? CVMutablePixelBuffer.Pool(pixelBufferAttributes: attributes, configuration: configuration)
                    let session = try held?.session ?? Self.makeSession()
                    held = (pool, session)
                    var buffer = try pool.makeMutablePixelBuffer(allocation)
                    buffer.attachments.removeAll()
                    let status = source.withUnsafeBuffer { source in buffer.withUnsafeBuffer { VTPixelTransferSessionTransferImage(session, from: source, to: $0) } }
                    try WindowServerError.require(status == noErr, .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
                    return buffer
                }
            }
            source.withUnsafeBuffer { source in
                let local = CVBufferCopyAttachments(source, .shouldNotPropagate) as? [String: AnyObject] ?? [:]
                copy.withUnsafeBuffer { target in
                    local.lazy.filter { !CVBufferHasAttachment(target, $0.key as CFString) }.forEach { key, value in CVBufferSetAttachment(target, key as CFString, value, .shouldNotPropagate) }
                }
            }
            return CVReadOnlyPixelBuffer(copy)
        }

        private static func makeSession() throws(WindowServerError) -> VTPixelTransferSession {
            var session: VTPixelTransferSession?
            let status = unsafe VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
            return try WindowServerError.require(status == noErr ? session : nil, or: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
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

    public func detached(using copier: Copier? = nil) throws(WindowServerError) -> Self {
        try Self(scope: scope, info: info, pixels: WindowServerError.catching { try (copier ?? self.copier ?? Copier()).copy(pixels) })
    }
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
        func scale(_ key: SCStreamFrameInfo) -> CGFloat? {
            let factor = CGFloat((value(key) as? NSNumber).flatMap { JSONValue($0).double } ?? 0)
            return factor.isFinite && factor > 0 ? factor : nil
        }
        let content = value(.contentRect)
        let area = Self.rect(content)
        switch (ServerTransport.integer(value(.status)).flatMap(SCFrameStatus.init(rawValue:)), content, area) {
        case (nil, _, _), (.complete?, .some, nil), (.started?, .some, nil): return nil
        case (let status?, _, _): self.status = status
        }
        screenRect = Self.rect(value(.screenRect))
        contentRect = area
        scaleFactor = scale(.scaleFactor)
        contentScale = scale(.contentScale)
        videoOrientation = ServerTransport.integer(value(.videoOrientation)).flatMap(CGImagePropertyOrientation.init(rawValue:))
        let shownAt: UInt64? = ServerTransport.integer(value(.displayTime))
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
