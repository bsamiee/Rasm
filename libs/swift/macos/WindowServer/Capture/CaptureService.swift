internal import AsyncAlgorithms
internal import CasePathsCore
package import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
internal import CoreVideo
package import Errors
internal import Foundation
package import Imaging
@unsafe @preconcurrency package import IOSurface
@unsafe @preconcurrency package import Metal
internal import PrivateSPI
@unsafe @preconcurrency package import ScreenCaptureKit

// --- [TYPES] ---------------------------------------------------------------------------

package enum CaptureMethod: String, Codable, Sendable, CaseIterable {
    case automatic
    case backingStore
    case screenCaptureKit
}

package struct WindowCaptureOptions: OptionSet, Sendable {
    package let rawValue: UInt32

    package init(rawValue: UInt32) { self.rawValue = rawValue }

    package static let bestResolution = Self(rawValue: 1 << 8)
    package static let ignoreGlobalClipShape = Self(rawValue: 1 << 11)
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let transientCaching: UInt32 = 2

// --- [MODELS] --------------------------------------------------------------------------

package final class StreamedWindowFrame: Sendable {
    package let bounds: CGRect
    package let surface: IOSurfaceRef

    init(bounds: CGRect, surface: IOSurfaceRef) {
        self.bounds = bounds
        self.surface = surface
        IOSurfaceIncrementUseCount(surface)
    }

    deinit { IOSurfaceDecrementUseCount(surface) }
}

struct Shot: Sendable {
    // --- [PROPERTIES]

    let scale: CGFloat?
    let longestSide: Int?
    let ignoreShadows: Bool
    let includeChildWindows: Bool

    // --- [CAPTURE]

    func capture(windows ids: [CGWindowID], area: CGRect?) async throws(DomainError<WindowServerReason>) -> CGImage {
        let subject = "windows \(ids)"
        let content = try await DomainError<WindowServerReason>.catching(subject: subject) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        let found = content.windows.filter { window in ids.contains(window.windowID) }
        let root = found.first { window in window.windowID == ids.first }
        let frame = area ?? found.map(\.frame).reduce(CGRect.null) { joint, next in joint.union(next) }
        return switch (root, ids.count == 1, found.count == ids.count && found.allSatisfy(\.isOnScreen)) {
        case (let root?, true, _): try await capture(root, area: area, subject: subject)
        case (.some, false, true): try await capture(screenRegions(of: frame, on: content.displays) { display in SCContentFilter(display: display, including: found) }, in: frame, subject: subject)
        case (nil, _, _), (.some, false, false): throw .init(subject: subject, reason: .absent)
        }
    }

    func capture(_ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, subject: String) async throws(DomainError<WindowServerReason>) -> CGImage {
        let fitted = fittedPixelSize(for: frame, at: scale ?? CGFloat(regions.map(\.filter.pointPixelScale).max() ?? 1), longestSide: longestSide)
        let shots: [(image: CGImage, frame: CGRect)] = try await DomainError<WindowServerReason>.catching(subject: subject) {
            try await withThrowingTaskGroup(of: (Int, (image: CGImage, frame: CGRect)).self) { group in
                regions.enumerated().forEach { index, region in
                    group.addTask {
                        (index, (try await capture(region.filter, region: region.frame, size: fittedPixelSize(for: region.frame, at: fitted.scale, longestSide: nil), subject: subject), region.frame))
                    }
                }
                let shots = try await Dictionary(uniqueKeysWithValues: group)
                return regions.indices.compactMap { index in shots[index] }
            }
        }
        return switch (shots.first, composite(shots, in: frame, scale: fitted.scale)) {
        case (.some, let image?): image
        case (nil, _): throw .init(subject: subject, reason: .absent)
        case (.some, nil): throw .init(subject: subject, reason: .imaging(DomainError<ImagingReason>(subject: subject, reason: .renderFailed(nil))))
        }
    }

    private func capture(_ window: SCWindow, area: CGRect?, subject: String) async throws(DomainError<WindowServerReason>) -> CGImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        return try await capture(filter, region: area, size: fittedPixelSize(for: area ?? window.frame, at: scale ?? CGFloat(filter.pointPixelScale), longestSide: longestSide), subject: subject)
    }

    private func capture(_ filter: SCContentFilter, region: CGRect?, size: (width: Int, height: Int, scale: CGFloat), subject: String) async throws(DomainError<WindowServerReason>) -> CGImage {
        let configuration = SCScreenshotConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadows = ignoreShadows
        configuration.includeChildWindows = includeChildWindows
        configuration.width = size.width
        configuration.height = size.height
        configuration.sourceRect = region.map { region in region.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY) } ?? configuration.sourceRect
        let output = try await DomainError<WindowServerReason>.catching(subject: subject) { try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration) }
        return switch output.sdrImage ?? output.hdrImage {
        case let image?: image
        case nil: throw .init(subject: subject, reason: .absent)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCaptureSource: Sendable {
    let backingStore: @Sendable (_ windows: [CGWindowID], _ options: WindowCaptureOptions, _ connection: Int32) -> [CGImage]
    let screenCaptureKit: @Sendable (_ windows: [CGWindowID], _ area: CGRect?, _ shot: Shot) async throws(DomainError<WindowServerReason>) -> CGImage
    let markTransient: @Sendable (CGImage) -> Void

    package static let live = Self(
        backingStore: { windows, options, connection in
            ((unsafe SLSHWCaptureWindowList?(connection, windows, Int32(windows.count), options.rawValue)?.takeRetainedValue() as? [AnyObject]) ?? []).compactMap { item in
                unsafe CFGetTypeID(item) == CGImage.typeID ? unsafeDowncast(item, to: CGImage.self) : nil
            }
        }, screenCaptureKit: { windows, area, shot async throws(DomainError<WindowServerReason>) in try await shot.capture(windows: windows, area: area) },
        markTransient: { image in _ = CGImageSetCachingFlags?(image, transientCaching) })
}

private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    // --- [PROPERTIES]

    private let bounds: CGRect
    private let frames: AsyncStream<StreamedWindowFrame>.Continuation

    init(bounds: CGRect, frames: AsyncStream<StreamedWindowFrame>.Continuation) {
        self.bounds = bounds
        self.frames = frames
    }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of _: SCStreamOutputType) {
        _ = (sampleBuffer.dataReadiness == .ready ? sampleBuffer.imageBuffer : nil).flatMap { buffer in unsafe CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() }.map { surface in
            frames.yield(StreamedWindowFrame(bounds: bounds, surface: surface))
        }
    }

    func stream(_: SCStream, didStopWithError _: any Error) { frames.finish() }
}

package struct CaptureService: Sendable {
    // --- [PROPERTIES]

    private static let sharedQueue = Result { () throws(DomainError<ImagingReason>) -> ImagingQueue in
        switch MTLCreateSystemDefaultDevice() {
        case let device?: try ImagingQueue(device: device)
        case nil: throw .init(subject: "window capture", reason: .allocationFailed("Metal device"))
        }
    }

    let connection: ServerConnection
    private let queue: Result<ImagingQueue, DomainError<ImagingReason>>
    private let method: CaptureMethod
    private let includeChildSheets: Bool
    private let backingStoreOptions: WindowCaptureOptions
    private let source: WindowCaptureSource

    package init(
        connection: ServerConnection, imagingQueue: ImagingQueue? = nil, method: CaptureMethod = .automatic, includeChildSheets: Bool = true,
        backingStoreOptions: WindowCaptureOptions = [.bestResolution, .ignoreGlobalClipShape], source: WindowCaptureSource = .live
    ) {
        self.connection = connection
        self.queue = imagingQueue.map { queue in .success(queue) } ?? Self.sharedQueue
        self.method = method
        self.includeChildSheets = includeChildSheets
        self.backingStoreOptions = backingStoreOptions
        self.source = source
    }

    private var imaging: ImagingQueue {
        get throws(DomainError<WindowServerReason>) { try DomainError<WindowServerReason>.catching(subject: "window capture", as: WindowServerReason.imaging, queue.get) }
    }

    // --- [CAPTURE]

    @concurrent package func captureWindow(
        _ windowID: CGWindowID, scale: CGFloat? = nil, region: CGRect? = nil, longestSide: Int? = nil, ignoreShadows: Bool = true
    ) async throws(DomainError<WindowServerReason>) -> (image: CGImage, bounds: CGRect, children: [CGWindowID]) {
        let subject = "window \(windowID)"
        let windows = connection.windows(reading: .spaces)
        let root = windows.filter { window in window.id == windowID }
        let family: [WindowRecord] =
            includeChildSheets
            ? Array(
                sequence(first: root) { (level: [WindowRecord]) -> [WindowRecord]? in
                    let next = windows.filter { window in window.id != windowID && level.contains { parent in window.parentID == parent.id } }
                    return next.isEmpty ? nil : next
                }.joined()) : root
        let joint = family.map(\.bounds).filter { frame in !frame.isEmpty }.reduce(CGRect.null) { joint, frame in joint.union(frame) }
        let bounds = joint.isNull ? root.first?.bounds ?? .zero : joint
        let children = family.dropFirst().map(\.id)
        let shot = Shot(scale: scale, longestSide: longestSide, ignoreShadows: ignoreShadows, includeChildWindows: includeChildSheets && children.isEmpty)
        let captured: (image: CGImage, children: [CGWindowID]) =
            switch method {
            case .backingStore: try backingStore([windowID] + children, family: family, bounds: bounds, region: region, longestSide: longestSide, subject: subject)
            case .screenCaptureKit, .automatic:
                switch (
                    await Result { () async throws(DomainError<WindowServerReason>) -> CGImage in
                        try await source.screenCaptureKit([windowID] + children, region ?? (children.isEmpty ? nil : bounds), shot)
                    }, method
                ) {
                case (.success(let image), _): (image, children)
                case (.failure(let error), .automatic) where error.reason != .cancelled:
                    try DomainError<WindowServerReason>.catching(subject: subject, as: { (fallback: DomainError<WindowServerReason>) in .attempts([error, fallback]) }) {
                        () throws(DomainError<WindowServerReason>) in
                        try backingStore([windowID] + children, family: family, bounds: bounds, region: region, longestSide: longestSide, subject: subject)
                    }
                case (.failure(let error), _): throw error
                }
            }
        source.markTransient(captured.image)
        return (captured.image, region ?? bounds, captured.children)
    }

    @concurrent package func capture(
        _ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, scale: CGFloat? = nil, longestSide: Int? = nil, ignoreShadows: Bool = true, fallbackDisplays: [SCDisplay] = [],
        subject: String = "screen regions"
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        let shot = Shot(scale: scale, longestSide: longestSide, ignoreShadows: ignoreShadows, includeChildWindows: true)
        let image: CGImage =
            switch (await Result { () async throws(DomainError<WindowServerReason>) -> CGImage in try await shot.capture(regions, in: frame, subject: subject) }, fallbackDisplays.isEmpty) {
            case (.success(let image), _): image
            case (.failure(let error), false) where error.reason.is(\.foundation):
                try await DomainError<WindowServerReason>.catching(
                    subject: subject, as: { (fallback: DomainError<WindowServerReason>) in fallback.reason == .cancelled ? fallback.reason : .attempts([error, fallback]) }
                ) { () async throws(DomainError<WindowServerReason>) -> CGImage in
                    try await shot.capture(screenRegions(of: frame, on: fallbackDisplays) { display in SCContentFilter(display: display, excludingWindows: []) }, in: frame, subject: subject)
                }
            case (.failure(let error), _): throw error
            }
        source.markTransient(image)
        return image
    }

    package func streamWindow(_ windowID: CGWindowID, configuration: SCStreamConfiguration = SCStreamConfiguration()) async throws(DomainError<WindowServerReason>) -> AsyncStream<StreamedWindowFrame>
    {
        let subject = "SCStream(\(windowID))"
        let content = try await DomainError<WindowServerReason>.catching(subject: subject) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        let window: SCWindow =
            switch content.windows.first(where: { window in window.windowID == windowID }) {
            case let window?: window
            case nil: throw .init(subject: subject, reason: .absent)
            }
        let (frames, continuation) = AsyncStream.makeStream(of: StreamedWindowFrame.self, bufferingPolicy: .bufferingNewest(1))
        let output = StreamOutput(bounds: window.frame, frames: continuation)
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: output)
        try DomainError<WindowServerReason>.catching(subject: subject) { try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: subject, qos: .userInteractive)) }
        try await DomainError<WindowServerReason>.catching(subject: subject) { try await stream.startCapture() }
        continuation.onTermination = { _ in stream.stopCapture(completionHandler: nil) }
        return frames
    }

    // --- [RENDERING]

    package func makeTexture(from image: CGImage) async throws(DomainError<WindowServerReason>) -> any MTLTexture { try await texture(of: CIImage(cgImage: image)) }

    package func makeTexture(from frame: StreamedWindowFrame) async throws(DomainError<WindowServerReason>) -> any MTLTexture { try await texture(of: CIImage(ioSurface: frame.surface)) }

    package func makeImage(from frame: StreamedWindowFrame) throws(DomainError<WindowServerReason>) -> CGImage {
        let queue = try imaging
        let image = try DomainError<WindowServerReason>.catching(subject: "window stream image", as: WindowServerReason.imaging) { () throws(DomainError<ImagingReason>) -> CGImage in
            try queue.createCGImage(from: CIImage(ioSurface: frame.surface))
        }
        source.markTransient(image)
        return image
    }

    private func texture(of image: CIImage) async throws(DomainError<WindowServerReason>) -> any MTLTexture {
        let queue = try imaging
        return try await DomainError<WindowServerReason>.catching(subject: "window texture", as: WindowServerReason.imaging) { () async throws(DomainError<ImagingReason>) -> any MTLTexture in
            let texture = try queue.makeTexture(width: Int(image.extent.width), height: Int(image.extent.height))
            _ = try await queue.render(image, to: texture)
            return texture
        }
    }

    // --- [BACKING_STORE]

    private func backingStore(
        _ ids: [CGWindowID], family: [WindowRecord], bounds: CGRect, region: CGRect?, longestSide: Int?, subject: String
    ) throws(DomainError<WindowServerReason>) -> (image: CGImage, children: [CGWindowID]) {
        let label = "\(subject) backing store"
        let shots = connection.withQueryConnection { (query: Int32) -> [(id: CGWindowID, image: CGImage)] in
            let batch = source.backingStore(ids, backingStoreOptions, query)
            return batch.count == ids.count
                ? zip(ids, batch).map { id, image in (id, image) } : ids.flatMap { id in source.backingStore([id], backingStoreOptions, query).prefix(1).map { image in (id, image) } }
        }
        let layers = shots.map { shot in (image: shot.image, frame: family.first { window in window.id == shot.id }?.bounds ?? bounds) }
        let scale: CGFloat =
            switch (shots.first?.id == ids.first, layers.first) {
            case (true, let root?): root.frame.width > 0 ? CGFloat(root.image.width) / root.frame.width : 1
            case (false, _), (true, nil): throw .init(subject: label, reason: .noBackingStore)
            }
        let composed: CGImage =
            switch composite(layers, in: bounds, scale: scale) {
            case let image?: image
            case nil: throw .init(subject: label, reason: .imaging(DomainError<ImagingReason>(subject: label, reason: .renderFailed(nil))))
            }
        let context = try imaging.ciContext
        let probe = CIFilter.areaMaximumAlpha()
        probe.inputImage = CIImage(cgImage: composed)
        probe.extent = CGRect(x: 0, y: 0, width: composed.width, height: composed.height)
        var peak = SIMD4<Float>.zero
        _ = probe.outputImage.map { output in unsafe context.render(output, toBitmap: &peak, rowBytes: MemoryLayout<SIMD4<Float>>.size, bounds: output.extent, format: .RGBAf, colorSpace: nil) }
        let cropped: CGImage? =
            region.map { region in composed.cropping(to: region.offsetBy(dx: -bounds.minX, dy: -bounds.minY).applying(CGAffineTransform(scaleX: scale, y: scale)).integral) } ?? composed
        let shown: CGImage =
            switch (peak.w > 0, cropped) {
            case (true, let image?): image
            case (false, _): throw .init(subject: label, reason: .noBackingStore)
            case (true, nil): throw .init(subject: label, reason: .absent)
            }
        let image =
            try longestSide.map { side throws(DomainError<WindowServerReason>) in
                try DomainError<WindowServerReason>.catching(subject: label, as: WindowServerReason.imaging) { () throws(DomainError<ImagingReason>) in
                    try shown.scaled(longestSide: side, using: context)
                }
            } ?? shown
        return (image, shots.dropFirst().map(\.id))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func fittedPixelSize(for frame: CGRect, at scale: CGFloat, longestSide: Int?) -> (width: Int, height: Int, scale: CGFloat) {
    let longest = max(frame.width, frame.height) * scale
    let fitted = scale * min(1, longestSide.flatMap { limit in limit > 0 && longest > 0 ? CGFloat(limit) / longest : nil } ?? 1)
    return (max(1, Int((frame.width * fitted).rounded())), max(1, Int((frame.height * fitted).rounded())), fitted)
}

private func screenRegions(of frame: CGRect, on displays: [SCDisplay], filter: (SCDisplay) -> SCContentFilter) -> [(filter: SCContentFilter, frame: CGRect)] {
    displays.compactMap { display in
        let shown = frame.intersection(display.frame)
        return shown.isEmpty ? nil : (filter(display), shown)
    }
}

private func composite(_ layers: [(image: CGImage, frame: CGRect)], in frame: CGRect, scale: CGFloat) -> CGImage? {
    let size = fittedPixelSize(for: frame, at: scale, longestSide: nil)
    let place = CGAffineTransform(scaleX: scale, y: scale)
    return switch (layers.first, layers.count) {
    case (let only?, 1) where only.frame == frame: only.image
    case (let base?, _):
        (base.image.colorSpace.flatMap { space in space.model == .rgb ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)).flatMap { space in
            unsafe CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }.flatMap { canvas in
            layers.forEach { layer in canvas.draw(layer.image, in: layer.frame.flippedTopLeft(in: frame).applying(place)) }
            return canvas.makeImage()
        }
    case (nil, _): nil
    }
}
