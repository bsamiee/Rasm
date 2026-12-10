public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
@unsafe @preconcurrency internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Foundation
public import Imaging
@unsafe @preconcurrency public import IOSurface
@unsafe @preconcurrency internal import Metal
internal import PrivateSPI.SkyLightSession
internal import PrivateSPI.WindowOverlay
@unsafe @preconcurrency public import ScreenCaptureKit

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaptureSourcePolicy: String, Hashable, Codable, Sendable, CaseIterable {
    case automatic
    case backingStore
    case screenCaptureKit
}

public struct WindowCaptureOptions: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let bestResolution = Self(rawValue: 1 << 8)
    public static let ignoreGlobalClipShape = Self(rawValue: 1 << 11)

    fileprivate var spi: SLSWindowCaptureOptions {
        var options = SLSWindowCaptureOptions()
        if contains(.bestResolution) { options.insert(.bestResolution) }
        if contains(.ignoreGlobalClipShape) { options.insert(.ignoreGlobalClipShape) }
        return options
    }
}

public struct CapturePolicy: Equatable, Sendable {
    // --- [PROPERTIES]

    public let source: CaptureSourcePolicy
    public let includeChildSheets: Bool
    public let markTransientCache: Bool
    public let rejectZeroAlphaBackingStore: Bool
    public let captureOptions: WindowCaptureOptions

    // --- [CONSTANTS]

    public static let `default` = Self()

    // --- [INITIALIZATION]

    public init(
        source: CaptureSourcePolicy = .automatic,
        includeChildSheets: Bool = true,
        markTransientCache: Bool = true,
        rejectZeroAlphaBackingStore: Bool = true,
        captureOptions: WindowCaptureOptions = [.bestResolution, .ignoreGlobalClipShape],
    ) {
        self.source = source
        self.includeChildSheets = includeChildSheets
        self.markTransientCache = markTransientCache
        self.rejectZeroAlphaBackingStore = rejectZeroAlphaBackingStore
        self.captureOptions = captureOptions
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CapturedWindowFrame: Sendable {
    public let windowID: CGWindowID
    public let image: CGImage
    public let capturedBounds: CGRect
    public let childWindowIDs: [CGWindowID]
    public let surface: IOSurfaceRef?

    public init(
        windowID: CGWindowID,
        image: CGImage,
        capturedBounds: CGRect,
        childWindowIDs: [CGWindowID] = [],
        surface: IOSurfaceRef? = nil,
    ) {
        self.windowID = windowID
        self.image = image
        self.capturedBounds = capturedBounds
        self.childWindowIDs = childWindowIDs
        self.surface = surface
    }

    public func makeTexture(using queue: ImagingQueue, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        if let surface {
            do {
                return try queue.makeTexture(from: surface, pixelFormat: pixelFormat)
            } catch {
                throw WindowServerError(subject: "window \(windowID) texture", reason: .foundation(error as NSError))
            }
        }
        do {
            let texture = try queue.makeTexture(
                width: max(1, image.width),
                height: max(1, image.height),
                usage: [.shaderRead, .shaderWrite],
                storageMode: .shared,
            )
            _ = try await queue.render(CIImage(cgImage: image), to: texture)
            return texture
        } catch {
            throw WindowServerError(subject: "window \(windowID) texture", reason: .foundation(error as NSError))
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let cgImageCachingTransient: UInt32 = 2

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCaptureSource: Sendable {
    package var captureBackingStore: @Sendable ([CGWindowID], WindowCaptureOptions, Int32) -> [CGImage]
    package var captureViaScreenCaptureKit: @Sendable (CGWindowID, CGRect?, Double) async throws(WindowServerError) -> CGImage
    package var markTransient: @Sendable (CGImage) -> Void
    package var streamWindow: @Sendable (CGWindowID, SCStreamConfiguration, CIContext?) -> AsyncStream<CapturedWindowFrame>

    package init(
        captureBackingStore: @escaping @Sendable ([CGWindowID], WindowCaptureOptions, Int32) -> [CGImage] = { _, _, _ in [] },
        captureViaScreenCaptureKit:
            @escaping @Sendable (CGWindowID, CGRect?, Double) async throws(WindowServerError) -> CGImage = {
                windowID,
                _,
                _ throws(WindowServerError) in
                throw WindowServerError(subject: "window \(windowID)", reason: .absent)
            },
        markTransient: @escaping @Sendable (CGImage) -> Void = { _ in },
        streamWindow: @escaping @Sendable (CGWindowID, SCStreamConfiguration, CIContext?) -> AsyncStream<CapturedWindowFrame> = { _, _, _ in
            AsyncStream { continuation in continuation.finish() }
        },
    ) {
        self.captureBackingStore = captureBackingStore
        self.captureViaScreenCaptureKit = captureViaScreenCaptureKit
        self.markTransient = markTransient
        self.streamWindow = streamWindow
    }

    package static let live = Self(
        captureBackingStore: { windowIDs, options, connectionID in
            guard !windowIDs.isEmpty else { return [] }
            let rawImages = rasm_window_capture_backing_store_copy(connectionID, windowIDs.span, options.spi.rawValue)
            guard let list = rawImages as? [AnyObject] else { return [] }
            return list.compactMap { item in
                unsafe CFGetTypeID(item) == CGImage.typeID ? unsafeDowncast(item, to: CGImage.self) : nil
            }
        },
        captureViaScreenCaptureKit: { windowID, captureRect, scale async throws(WindowServerError) in
            try await captureViaScreenCaptureKit(windowID: windowID, captureRect: captureRect, scale: scale)
        },
        markTransient: { image in
            rasm_window_image_caching_flags_set(image, cgImageCachingTransient)
        },
        streamWindow: { windowID, configuration, ciContext in
            let fallbackContext = ciContext ?? CIContext(options: [.cacheIntermediates: false])
            return AsyncStream { continuation in
                let (stopSignals, stopContinuation) = AsyncStream<Void>.makeStream()
                let task = Task {
                    guard
                        let stream = await startCaptureStream(
                            windowID: windowID,
                            configuration: configuration,
                            ciContext: fallbackContext,
                            continuation: continuation,
                        )
                    else {
                        continuation.finish()
                        return
                    }
                    for await _ in stopSignals {
                        break
                    }
                    _ = try? await stream.stopCapture()
                }
                continuation.onTermination = { @Sendable _ in
                    stopContinuation.finish()
                    task.cancel()
                }
            }
        },
    )

    private static func captureViaScreenCaptureKit(
        windowID: CGWindowID,
        captureRect: CGRect?,
        scale: Double,
    ) async throws(WindowServerError) -> CGImage {
        do {
            let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let targetWindow = shareable.windows.first(where: { window in window.windowID == windowID }) else {
                throw WindowServerError(subject: "window \(windowID)", reason: .absent)
            }
            let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
            let config = SCStreamConfiguration()
            config.scalesToFit = false
            config.width = max(1, Int(((captureRect?.width ?? targetWindow.frame.width) * scale).rounded()))
            config.height = max(1, Int(((captureRect?.height ?? targetWindow.frame.height) * scale).rounded()))
            config.showsCursor = false

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch let error as WindowServerError {
            throw error
        } catch {
            throw WindowServerError(subject: "SCScreenshotManager(\(windowID))", reason: .foundation(error as NSError))
        }
    }

    private static func startCaptureStream(
        windowID: CGWindowID,
        configuration: SCStreamConfiguration,
        ciContext: CIContext,
        continuation: AsyncStream<CapturedWindowFrame>.Continuation,
    ) async -> SCStream? {
        do {
            let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let targetWindow = shareable.windows.first(where: { window in window.windowID == windowID }) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
            let output = StreamSampleOutput(
                windowID: windowID,
                bounds: targetWindow.frame,
                ciContext: ciContext,
                continuation: continuation,
            )
            let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
            let queue = DispatchQueue(label: "rasm.capture.stream.\(windowID)", qos: .userInteractive)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            return stream
        } catch {
            return nil
        }
    }
}

public final class CaptureService: Sendable {
    // --- [PROPERTIES]

    private let connection: ServerConnection
    private let catalog: WindowCatalog
    private let imagingQueue: ImagingQueue?
    private let source: WindowCaptureSource
    private let policy: CapturePolicy

    // --- [INITIALIZATION]

    public convenience init(
        connection: ServerConnection,
        catalog: WindowCatalog,
        imagingQueue: ImagingQueue? = nil,
        policy: CapturePolicy = .default,
    ) {
        self.init(
            connection: connection,
            catalog: catalog,
            source: .live,
            imagingQueue: imagingQueue,
            policy: policy,
        )
    }

    package init(
        connection: ServerConnection,
        catalog: WindowCatalog,
        source: WindowCaptureSource,
        imagingQueue: ImagingQueue? = nil,
        policy: CapturePolicy = .default,
    ) {
        self.connection = connection
        self.catalog = catalog
        self.imagingQueue = imagingQueue
        self.source = source
        self.policy = policy
    }

    // --- [CAPTURE]

    public func captureWindow(_ windowID: CGWindowID, scale: Double = 2) async throws(WindowServerError) -> CapturedWindowFrame {
        let windows = catalog.allWindows(options: [.spaces])
        let composite = Self.compositeRegion(for: windowID, in: windows, includeChildren: policy.includeChildSheets)
        let fallbackBounds = windows.first { window in window.id == windowID }?.bounds ?? .zero
        let targetBounds = composite?.bounds ?? fallbackBounds
        let childIDs = composite?.childIDs ?? []

        switch policy.source {
            case .backingStore:
                return try captureFromBackingStore(
                    windowID: windowID,
                    childIDs: childIDs,
                    bounds: targetBounds,
                    windows: windows,
                )
            case .screenCaptureKit:
                return try await captureFromScreenCaptureKit(
                    windowID: windowID,
                    childIDs: childIDs,
                    bounds: targetBounds,
                    scale: scale,
                )
            case .automatic:
                if let frame = try? captureFromBackingStore(
                    windowID: windowID,
                    childIDs: childIDs,
                    bounds: targetBounds,
                    windows: windows,
                ) {
                    return frame
                }
                return try await captureFromScreenCaptureKit(
                    windowID: windowID,
                    childIDs: childIDs,
                    bounds: targetBounds,
                    scale: scale,
                )
        }
    }

    public func streamWindow(_ windowID: CGWindowID, configuration: SCStreamConfiguration = SCStreamConfiguration()) -> AsyncStream<CapturedWindowFrame> {
        source.streamWindow(windowID, configuration, imagingQueue?.ciContext)
    }

    public func makeTexture(from frame: CapturedWindowFrame) async throws(WindowServerError) -> any MTLTexture {
        guard let queue = imagingQueue else {
            throw WindowServerError(subject: "ImagingQueue", reason: .notOpen)
        }
        return try await frame.makeTexture(using: queue)
    }

    // --- [GEOMETRY]

    public static func compositeRegion(
        for windowID: CGWindowID,
        in windows: [WindowRecord],
        includeChildren: Bool,
    ) -> (bounds: CGRect, childIDs: [CGWindowID])? {
        guard let root = windows.first(where: { window in window.id == windowID }) else { return nil }
        guard includeChildren else { return (root.bounds, []) }

        let byParent = Dictionary(grouping: windows.compactMap { window in window.parentID.map { parent in (parent, window) } }, by: \.0)
        let descendants = sequence(state: (queue: [windowID], cursor: 0, visited: Set([windowID]))) { state -> [WindowRecord]? in
            guard state.cursor < state.queue.count else { return nil }
            let parentID = state.queue[state.cursor]
            state.cursor += 1
            let children = (byParent[parentID] ?? []).map(\.1).filter { candidate in
                state.visited.insert(candidate.id).inserted
            }
            state.queue.append(contentsOf: children.map(\.id))
            return children
        }.flatMap(\.self)

        let union = descendants.reduce(root.bounds) { partial, child in
            switch (partial.isEmpty, child.bounds.isEmpty) {
                case (_, true): partial
                case (true, false): child.bounds
                case (false, false): partial.union(child.bounds)
            }
        }
        return (union, descendants.map(\.id))
    }

    public static func compositeWindowImages(
        _ images: [CGImage],
        windowIDs: [CGWindowID],
        windows: [WindowRecord],
        targetBounds: CGRect,
        ciContext: CIContext? = nil,
    ) -> CGImage? {
        guard let primary = images.first else { return nil }
        guard images.count > 1, !targetBounds.isEmpty else { return primary }

        let rootBounds = windows.first { window in window.id == windowIDs.first }?.bounds ?? targetBounds
        let scale: CGFloat = rootBounds.width > 0 ? CGFloat(primary.width) / rootBounds.width : 1
        let canvasBounds = CGRect(
            x: 0,
            y: 0,
            width: max(1, (targetBounds.width * scale).rounded()),
            height: max(1, (targetBounds.height * scale).rounded()),
        )

        let layers = zip(windowIDs, images).map { wid, cgImage -> CIImage in
            let frame = windows.first { window in window.id == wid }?.bounds ?? targetBounds
            let offsetX = (frame.minX - targetBounds.minX) * scale
            let offsetY = (targetBounds.maxY - frame.maxY) * scale
            let ci = CIImage(cgImage: cgImage)
            let targetWidth = max(1, frame.width * scale)
            let targetHeight = max(1, frame.height * scale)
            let sx = ci.extent.width > 0 ? targetWidth / ci.extent.width : 1
            let sy = ci.extent.height > 0 ? targetHeight / ci.extent.height : 1
            return ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy).translatedBy(x: offsetX / sx, y: offsetY / sy))
        }

        let composed = layers.dropFirst().reduce(layers[0]) { base, sheet in
            sheet.composited(over: base)
        }
        let context = ciContext ?? CIContext(options: [.cacheIntermediates: false])
        return context.createCGImage(composed, from: canvasBounds) ?? primary
    }

    public static func hasVisibleAlpha(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }
        let sampleSize = 8
        var alphaPixels = [UInt8](repeating: 0, count: sampleSize * sampleSize)
        let rendered = alphaPixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard
                let context = unsafe CGContext(
                    data: rawBuffer.baseAddress,
                    width: sampleSize,
                    height: sampleSize,
                    bitsPerComponent: 8,
                    bytesPerRow: sampleSize,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue),
                )
            else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
            return true
        }
        return !rendered || alphaPixels.contains { byte in byte > 0 }
    }

    // --- [PRIVATE_HELPERS]

    private func captureFromBackingStore(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        bounds: CGRect,
        windows: [WindowRecord],
    ) throws(WindowServerError) -> CapturedWindowFrame {
        let requestedIDs = [windowID] + (policy.includeChildSheets ? childIDs : [])
        let images = source.captureBackingStore(requestedIDs, policy.captureOptions, connection.sharedConnectionID)
        guard
            let composed = Self.compositeWindowImages(
                images,
                windowIDs: requestedIDs,
                windows: windows,
                targetBounds: bounds,
                ciContext: imagingQueue?.ciContext,
            )
        else {
            throw WindowServerError(subject: "window \(windowID) backing store", reason: .noBackingStore)
        }
        return try finalizeFrame(
            windowID: windowID,
            image: composed,
            bounds: bounds,
            childIDs: childIDs,
            surface: nil,
        )
    }

    private func captureFromScreenCaptureKit(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        bounds: CGRect,
        scale: Double,
    ) async throws(WindowServerError) -> CapturedWindowFrame {
        let image = try await source.captureViaScreenCaptureKit(
            windowID,
            policy.includeChildSheets && !childIDs.isEmpty ? bounds : nil,
            scale,
        )
        return try finalizeFrame(
            windowID: windowID,
            image: image,
            bounds: bounds,
            childIDs: childIDs,
            surface: nil,
        )
    }

    private func finalizeFrame(
        windowID: CGWindowID,
        image: CGImage,
        bounds: CGRect,
        childIDs: [CGWindowID],
        surface: IOSurfaceRef?,
    ) throws(WindowServerError) -> CapturedWindowFrame {
        if policy.rejectZeroAlphaBackingStore, !Self.hasVisibleAlpha(image) {
            throw WindowServerError(subject: "window \(windowID) backing store", reason: .noBackingStore)
        }
        if policy.markTransientCache {
            source.markTransient(image)
        }
        return CapturedWindowFrame(
            windowID: windowID,
            image: image,
            capturedBounds: bounds,
            childWindowIDs: childIDs,
            surface: surface,
        )
    }
    // --- [STREAM_DELEGATE]
}

private final class StreamSampleOutput: NSObject, SCStreamOutput, Sendable {
    private let windowID: CGWindowID
    private let bounds: CGRect
    private let ciContext: CIContext
    private let continuation: AsyncStream<CapturedWindowFrame>.Continuation

    init(
        windowID: CGWindowID,
        bounds: CGRect,
        ciContext: CIContext,
        continuation: AsyncStream<CapturedWindowFrame>.Continuation,
    ) {
        self.windowID = windowID
        self.bounds = bounds
        self.ciContext = ciContext
        self.continuation = continuation
    }

    func stream(_ _: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let surface = unsafe CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        let ciImage = CIImage(cvImageBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        rasm_window_image_caching_flags_set(cgImage, cgImageCachingTransient)
        continuation.yield(
            CapturedWindowFrame(
                windowID: windowID,
                image: cgImage,
                capturedBounds: bounds,
                surface: surface,
            )
        )
    }
}
