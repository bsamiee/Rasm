internal import CasePathsCore
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
@unsafe @preconcurrency internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Foundation
public import Imaging
@unsafe @preconcurrency public import IOSurface
@unsafe @preconcurrency internal import Metal
internal import PrivateSPI.WindowCapture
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
        SLSWindowCaptureOptions(rawValue: rawValue)
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let cgImageCachingTransient: UInt32 = 2
private let fallbackCIContext = CIContext(options: [.cacheIntermediates: false])

// --- [MODELS] --------------------------------------------------------------------------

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

public struct CaptureRequestOptions: Sendable {
    // --- [PROPERTIES]

    public let sourceRect: CGRect?
    public let longestSide: Int?
    public let ignoreShadows: Bool
    public let fallbackDisplays: [SCDisplay]

    // --- [CONSTANTS]

    public static let `default` = Self()

    // --- [INITIALIZATION]

    public init(
        sourceRect: CGRect? = nil,
        longestSide: Int? = nil,
        ignoreShadows: Bool = true,
        fallbackDisplays: [SCDisplay] = [],
    ) {
        self.sourceRect = sourceRect
        self.longestSide = longestSide
        self.ignoreShadows = ignoreShadows
        self.fallbackDisplays = fallbackDisplays
    }
}

public struct CapturedWindowFrame: Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let image: CGImage
    public let capturedBounds: CGRect
    public let childWindowIDs: [CGWindowID]
    public let surface: IOSurfaceRef?

    // --- [INITIALIZATION]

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

    // --- [TEXTURES]

    public func makeTexture(using queue: ImagingQueue, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        if let surface {
            do throws(ImagingError) {
                return try queue.makeTexture(from: surface, pixelFormat: pixelFormat)
            } catch {
                throw WindowServerError(subject: "window \(windowID) texture", reason: .foundation(error as NSError))
            }
        }
        do throws(ImagingError) {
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

public struct StreamedWindowFrame: Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let capturedBounds: CGRect
    public let surface: IOSurfaceRef

    // --- [INITIALIZATION]

    public init(
        windowID: CGWindowID,
        capturedBounds: CGRect,
        surface: IOSurfaceRef,
    ) {
        self.windowID = windowID
        self.capturedBounds = capturedBounds
        self.surface = surface
    }

    // --- [PROJECTIONS]

    public func makeTexture(using queue: ImagingQueue, pixelFormat: MTLPixelFormat? = nil) throws(WindowServerError) -> any MTLTexture {
        do throws(ImagingError) {
            return try queue.makeTexture(from: surface, pixelFormat: pixelFormat)
        } catch {
            throw WindowServerError(subject: "window \(windowID) stream texture", reason: .foundation(error as NSError))
        }
    }

    public func makeCGImage(using queue: ImagingQueue) -> CGImage? {
        let ciImage = CIImage(ioSurface: surface)
        guard let cgImage = try? queue.createCGImage(from: ciImage) else { return nil }
        rasm_window_image_caching_flags_set(cgImage, cgImageCachingTransient)
        return cgImage
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCaptureSource: Sendable {
    package var captureBackingStore: @Sendable ([CGWindowID], WindowCaptureOptions, Int32) -> [CGImage]
    package var captureViaScreenCaptureKit: @Sendable (CGWindowID, CGRect?, Double, CaptureRequestOptions) async throws(WindowServerError) -> CGImage
    package var captureScreenshot: @Sendable (SCContentFilter, SCScreenshotConfiguration, String) async throws(WindowServerError) -> CGImage
    package var markTransient: @Sendable (CGImage) -> Void
    package var streamWindow: @Sendable (CGWindowID, SCStreamConfiguration) -> AsyncStream<StreamedWindowFrame>

    package init(
        captureBackingStore: @escaping @Sendable ([CGWindowID], WindowCaptureOptions, Int32) -> [CGImage] = { _, _, _ in [] },
        captureViaScreenCaptureKit:
            @escaping @Sendable (CGWindowID, CGRect?, Double, CaptureRequestOptions) async throws(WindowServerError) -> CGImage = {
                windowID,
                _,
                _,
                _ throws(WindowServerError) in
                throw WindowServerError(subject: "window \(windowID)", reason: .absent)
            },
        captureScreenshot:
            @escaping @Sendable (SCContentFilter, SCScreenshotConfiguration, String) async throws(WindowServerError) -> CGImage = {
                filter,
                configuration,
                subject async throws(WindowServerError) in
                try await Self.liveCaptureScreenshot(contentFilter: filter, configuration: configuration, subject: subject)
            },
        markTransient: @escaping @Sendable (CGImage) -> Void = { _ in },
        streamWindow: @escaping @Sendable (CGWindowID, SCStreamConfiguration) -> AsyncStream<StreamedWindowFrame> = { _, _ in
            AsyncStream { continuation in continuation.finish() }
        },
    ) {
        self.captureBackingStore = captureBackingStore
        self.captureViaScreenCaptureKit = captureViaScreenCaptureKit
        self.captureScreenshot = captureScreenshot
        self.markTransient = markTransient
        self.streamWindow = streamWindow
    }

    package static let live = Self(
        captureBackingStore: { windowIDs, options, connectionID in
            guard !windowIDs.isEmpty else { return [] }
            let rawImages = rasm_window_capture_backing_store_copy(connectionID, windowIDs.span, options.spi)
            guard let list = rawImages as? [AnyObject] else { return [] }
            return list.compactMap { item in
                unsafe CFGetTypeID(item) == CGImage.typeID ? unsafeDowncast(item, to: CGImage.self) : nil
            }
        },
        captureViaScreenCaptureKit: { windowID, captureRect, scale, options async throws(WindowServerError) in
            try await captureWindowViaScreenCaptureKit(
                windowID: windowID,
                captureRect: captureRect,
                scale: scale,
                options: options,
            )
        },
        captureScreenshot: { filter, configuration, subject async throws(WindowServerError) in
            try await liveCaptureScreenshot(contentFilter: filter, configuration: configuration, subject: subject)
        },
        markTransient: { image in
            rasm_window_image_caching_flags_set(image, cgImageCachingTransient)
        },
        streamWindow: { windowID, configuration in
            AsyncStream { continuation in
                let (stopSignals, stopContinuation) = AsyncStream<Void>.makeStream()
                let task = Task {
                    guard
                        let stream = await startCaptureStream(
                            windowID: windowID,
                            configuration: configuration,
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

    private static func captureWindowViaScreenCaptureKit(
        windowID: CGWindowID,
        captureRect: CGRect?,
        scale: Double,
        options: CaptureRequestOptions,
    ) async throws(WindowServerError) -> CGImage {
        let subject = "SCScreenshotManager(\(windowID))"
        let shareable = try await runScreenCaptureKit(subject: subject) {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        guard let targetWindow = shareable.windows.first(where: { window in window.windowID == windowID }) else {
            throw WindowServerError(subject: "window \(windowID)", reason: .absent)
        }
        let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
        let targetBounds = options.sourceRect ?? captureRect ?? targetWindow.frame
        let effectiveScale = scale > 0 ? CGFloat(scale) : CGFloat(filter.pointPixelScale)
        let configuration = makeScreenshotConfiguration(
            frame: targetBounds,
            filter: filter,
            scale: effectiveScale,
            longestSide: options.longestSide,
            ignoreShadows: options.ignoreShadows,
            applySourceRect: options.sourceRect != nil,
        )
        return try await liveCaptureScreenshot(contentFilter: filter, configuration: configuration, subject: subject)
    }

    fileprivate static func liveCaptureScreenshot(
        contentFilter filter: SCContentFilter,
        configuration: SCScreenshotConfiguration,
        subject: String,
    ) async throws(WindowServerError) -> CGImage {
        let output = try await runScreenCaptureKit(subject: subject) {
            try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration)
        }
        guard let image = output.sdrImage ?? output.hdrImage else {
            throw WindowServerError(subject: subject, reason: .absent)
        }
        return image
    }

    private static func runScreenCaptureKit<Value>(
        subject: String,
        _ work: () async throws -> Value,
    ) async throws(WindowServerError) -> Value {
        do {
            return try await work()
        } catch is CancellationError {
            throw WindowServerError(subject: subject, reason: .cancelled)
        } catch {
            throw WindowServerError(subject: subject, reason: .foundation(error as NSError))
        }
    }

    fileprivate static func makeScreenshotConfiguration(
        frame: CGRect,
        filter: SCContentFilter,
        scale: CGFloat,
        longestSide: Int?,
        ignoreShadows: Bool,
        applySourceRect: Bool,
    ) -> SCScreenshotConfiguration {
        let size = fittedPixelSize(for: frame, at: scale, longestSide: longestSide)
        let configuration = SCScreenshotConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadows = ignoreShadows
        configuration.width = size.width
        configuration.height = size.height
        if applySourceRect {
            configuration.sourceRect = frame.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY)
        }
        return configuration
    }

    private static func startCaptureStream(
        windowID: CGWindowID,
        configuration: SCStreamConfiguration,
        continuation: AsyncStream<StreamedWindowFrame>.Continuation,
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

    public func captureWindow(
        _ windowID: CGWindowID,
        scale: Double = 2,
        options: CaptureRequestOptions = .default,
    ) async throws(WindowServerError) -> CapturedWindowFrame {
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
                    options: options,
                )
            case .screenCaptureKit:
                return try await captureFromScreenCaptureKit(
                    windowID: windowID,
                    childIDs: childIDs,
                    bounds: targetBounds,
                    scale: scale,
                    options: options,
                )
            case .automatic:
                do throws(WindowServerError) {
                    return try await captureFromScreenCaptureKit(
                        windowID: windowID,
                        childIDs: childIDs,
                        bounds: targetBounds,
                        scale: scale,
                        options: options,
                    )
                } catch let scError where !scError.reason.is(\.cancelled) {
                    do throws(WindowServerError) {
                        return try captureFromBackingStore(
                            windowID: windowID,
                            childIDs: childIDs,
                            bounds: targetBounds,
                            windows: windows,
                            options: options,
                        )
                    } catch {
                        throw WindowServerError(subject: "window \(windowID)", reason: .attempts([scError, error]))
                    }
                }
        }
    }

    public func captureFilter(
        _ filter: SCContentFilter,
        frame: CGRect,
        scale: Double? = nil,
        options: CaptureRequestOptions = .default,
        subject: String = "SCContentFilter",
    ) async throws(WindowServerError) -> CGImage {
        let targetFrame = options.sourceRect ?? frame
        let density: CGFloat = scale.map { value in CGFloat(value) } ?? CGFloat(filter.pointPixelScale)
        let configuration = WindowCaptureSource.makeScreenshotConfiguration(
            frame: targetFrame,
            filter: filter,
            scale: density,
            longestSide: options.longestSide,
            ignoreShadows: options.ignoreShadows,
            applySourceRect: true,
        )
        do throws(WindowServerError) {
            let image = try await source.captureScreenshot(filter, configuration, subject)
            if policy.markTransientCache {
                source.markTransient(image)
            }
            return image
        } catch let firstError where firstError.reason.is(\.foundation) && !options.fallbackDisplays.isEmpty {
            let regions: [(filter: SCContentFilter, frame: CGRect)] = options.fallbackDisplays.compactMap { display in
                let intersected = targetFrame.intersection(display.frame)
                return intersected.isEmpty ? nil : (SCContentFilter(display: display, excludingWindows: []), intersected)
            }
            guard !regions.isEmpty else { throw firstError }
            do throws(WindowServerError) {
                return try await captureRegions(regions, in: targetFrame, options: options, subject: subject)
            } catch let secondError where secondError.reason.is(\.foundation) {
                throw WindowServerError(subject: subject, reason: .attempts([firstError, secondError]))
            }
        }
    }

    public func captureRegions(
        _ parts: [(filter: SCContentFilter, frame: CGRect)],
        in totalFrame: CGRect,
        options: CaptureRequestOptions = .default,
        subject: String = "regions",
    ) async throws(WindowServerError) -> CGImage {
        guard !parts.isEmpty, totalFrame.width > 0, totalFrame.height > 0 else {
            throw WindowServerError(subject: subject, reason: .absent)
        }
        let density = CGFloat(parts.map(\.filter.pointPixelScale).max() ?? 1)
        let size = fittedPixelSize(for: totalFrame, at: density, longestSide: options.longestSide)
        let across = CGFloat(size.width) / totalFrame.width
        let down = CGFloat(size.height) / totalFrame.height
        let capture = source.captureScreenshot
        let ignoreShadows = options.ignoreShadows

        let shots = try await captureRegionPartsConcurrently(
            parts,
            across: across,
            down: down,
            ignoreShadows: ignoreShadows,
            subject: subject,
            capture: capture,
        )

        let resolved: CGImage =
            if shots.count == 1, let only = shots.first, only.frame == totalFrame {
                only.image
            } else if let composed = Self.compositeRegionImages(shots, in: totalFrame, size: size, ciContext: imagingQueue?.ciContext) {
                composed
            } else {
                throw WindowServerError(subject: subject, reason: .absent)
            }

        if policy.markTransientCache {
            source.markTransient(resolved)
        }
        return resolved
    }

    public func streamWindow(_ windowID: CGWindowID, configuration: SCStreamConfiguration = SCStreamConfiguration()) -> AsyncStream<StreamedWindowFrame> {
        source.streamWindow(windowID, configuration)
    }

    public func makeTexture(from frame: CapturedWindowFrame) async throws(WindowServerError) -> any MTLTexture {
        guard let queue = imagingQueue else {
            throw WindowServerError(subject: "ImagingQueue", reason: .notOpen)
        }
        return try await frame.makeTexture(using: queue)
    }

    public func makeTexture(from frame: StreamedWindowFrame, pixelFormat: MTLPixelFormat? = nil) throws(WindowServerError) -> any MTLTexture {
        guard let queue = imagingQueue else {
            throw WindowServerError(subject: "ImagingQueue", reason: .notOpen)
        }
        return try frame.makeTexture(using: queue, pixelFormat: pixelFormat)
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
        let size = (
            width: max(1, Int((targetBounds.width * scale).rounded())),
            height: max(1, Int((targetBounds.height * scale).rounded())),
        )
        let parts = zip(windowIDs, images).map { wid, cgImage in
            (image: cgImage, frame: windows.first { window in window.id == wid }?.bounds ?? targetBounds)
        }
        return compositeRegionImages(parts, in: targetBounds, size: size, ciContext: ciContext) ?? primary
    }

    public static func compositeRegionImages(
        _ parts: [(image: CGImage, frame: CGRect)],
        in totalFrame: CGRect,
        size: (width: Int, height: Int),
        ciContext: CIContext? = nil,
    ) -> CGImage? {
        guard let firstPart = parts.first, size.width > 0, size.height > 0, totalFrame.width > 0, totalFrame.height > 0 else { return nil }
        let scaleX = CGFloat(size.width) / totalFrame.width
        let scaleY = CGFloat(size.height) / totalFrame.height
        let canvasBounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)

        let layers = parts.map { part -> CIImage in
            let offsetX = (part.frame.minX - totalFrame.minX) * scaleX
            let offsetY = (totalFrame.maxY - part.frame.maxY) * scaleY
            let ci = CIImage(cgImage: part.image)
            let targetWidth = max(1, part.frame.width * scaleX)
            let targetHeight = max(1, part.frame.height * scaleY)
            let sx = ci.extent.width > 0 ? targetWidth / ci.extent.width : 1
            let sy = ci.extent.height > 0 ? targetHeight / ci.extent.height : 1
            return ci.transformed(by: CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: offsetX, ty: offsetY))
        }

        let composed = layers.dropFirst().reduce(layers[0]) { base, overlay in
            overlay.composited(over: base)
        }
        let context = ciContext ?? fallbackCIContext
        let rawSpace = firstPart.image.colorSpace
        let colorSpace = (rawSpace?.model == .rgb ? rawSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)
        return context.createCGImage(composed, from: canvasBounds, format: .RGBA8, colorSpace: colorSpace)
    }

    public static func hasVisibleAlpha(_ image: CGImage, using context: CIContext? = nil) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }
        let ciImage = CIImage(cgImage: image)
        let filter = CIFilter.areaMaximumAlpha()
        filter.inputImage = ciImage
        filter.extent = ciImage.extent
        guard let output = filter.outputImage else { return true }
        var pixel: SIMD4<UInt8> = .zero
        let activeContext = context ?? fallbackCIContext
        unsafe activeContext.render(
            output,
            toBitmap: &pixel,
            rowBytes: MemoryLayout<SIMD4<UInt8>>.size,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil,
        )
        return pixel.w > 0
    }

    // --- [PRIVATE_HELPERS]

    private func captureFromBackingStore(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        bounds: CGRect,
        windows: [WindowRecord],
        options: CaptureRequestOptions,
    ) throws(WindowServerError) -> CapturedWindowFrame {
        let requestedIDs = [windowID] + (policy.includeChildSheets ? childIDs : [])
        let images = connection.withQueryConnection { queryID in
            source.captureBackingStore(requestedIDs, policy.captureOptions, queryID)
        }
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
        let adjusted = try applyCropAndScale(
            to: composed,
            sourceBounds: bounds,
            options: options,
            subject: "window \(windowID) backing store",
        )
        return try finalizeFrame(
            windowID: windowID,
            image: adjusted,
            bounds: options.sourceRect ?? bounds,
            childIDs: childIDs,
            checkZeroAlpha: policy.rejectZeroAlphaBackingStore,
        )
    }

    private func captureFromScreenCaptureKit(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        bounds: CGRect,
        scale: Double,
        options: CaptureRequestOptions,
    ) async throws(WindowServerError) -> CapturedWindowFrame {
        let captureRect = options.sourceRect ?? (policy.includeChildSheets && !childIDs.isEmpty ? bounds : nil)
        let image = try await source.captureViaScreenCaptureKit(
            windowID,
            captureRect,
            scale,
            options,
        )
        return try finalizeFrame(
            windowID: windowID,
            image: image,
            bounds: options.sourceRect ?? bounds,
            childIDs: childIDs,
            checkZeroAlpha: false,
        )
    }

    private func applyCropAndScale(
        to image: CGImage,
        sourceBounds: CGRect,
        options: CaptureRequestOptions,
        subject: String,
    ) throws(WindowServerError) -> CGImage {
        let cropped: CGImage =
            if let targetRect = options.sourceRect, targetRect != sourceBounds, sourceBounds.width > 0, sourceBounds.height > 0 {
                try Self.crop(image, to: targetRect, within: sourceBounds, subject: subject)
            } else {
                image
            }
        guard let longestSide = options.longestSide, longestSide > 0 else { return cropped }
        do throws(ImagingError) {
            return try cropped.scaled(longestSide: longestSide, using: imagingQueue?.ciContext ?? fallbackCIContext)
        } catch {
            throw WindowServerError(subject: subject, reason: .foundation(error as NSError))
        }
    }

    private static func crop(
        _ image: CGImage,
        to targetRect: CGRect,
        within sourceBounds: CGRect,
        subject: String,
    ) throws(WindowServerError) -> CGImage {
        let scaleX = CGFloat(image.width) / sourceBounds.width
        let scaleY = CGFloat(image.height) / sourceBounds.height
        let pixelCrop = CGRect(
            x: (targetRect.minX - sourceBounds.minX) * scaleX,
            y: (targetRect.minY - sourceBounds.minY) * scaleY,
            width: targetRect.width * scaleX,
            height: targetRect.height * scaleY,
        ).integral
        guard !pixelCrop.isEmpty, let clipped = image.cropping(to: pixelCrop) else {
            throw WindowServerError(subject: subject, reason: .absent)
        }
        return clipped
    }

    private func finalizeFrame(
        windowID: CGWindowID,
        image: CGImage,
        bounds: CGRect,
        childIDs: [CGWindowID],
        checkZeroAlpha: Bool,
    ) throws(WindowServerError) -> CapturedWindowFrame {
        if checkZeroAlpha, !Self.hasVisibleAlpha(image, using: imagingQueue?.ciContext) {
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
            surface: nil,
        )
    }

    private func captureRegionPartsConcurrently(
        _ parts: [(filter: SCContentFilter, frame: CGRect)],
        across: CGFloat,
        down: CGFloat,
        ignoreShadows: Bool,
        subject: String,
        capture: @escaping @Sendable (SCContentFilter, SCScreenshotConfiguration, String) async throws(WindowServerError) -> CGImage,
    ) async throws(WindowServerError) -> [(image: CGImage, frame: CGRect)] {
        if parts.count == 1, let only = parts.first {
            let configuration = makeRegionConfiguration(part: only.frame, filter: only.filter, across: across, down: down, ignoreShadows: ignoreShadows)
            return [(try await capture(only.filter, configuration, subject), only.frame)]
        }
        let outcome = await withTaskGroup(of: (Int, Result<(image: CGImage, frame: CGRect), WindowServerError>).self) { group -> Result<[(image: CGImage, frame: CGRect)], WindowServerError> in
            for (index, part) in parts.enumerated() {
                group.addTask {
                    let configuration = makeRegionConfiguration(part: part.frame, filter: part.filter, across: across, down: down, ignoreShadows: ignoreShadows)
                    let result = await Result { () async throws(WindowServerError) -> (image: CGImage, frame: CGRect) in
                        (try await capture(part.filter, configuration, subject), part.frame)
                    }
                    return (index, result)
                }
            }
            var ordered = [(image: CGImage, frame: CGRect)?](repeating: nil, count: parts.count)
            for await (index, itemResult) in group {
                switch itemResult {
                    case .success(let shot):
                        ordered[index] = shot
                    case .failure(let error):
                        group.cancelAll()
                        return .failure(error)
                }
            }
            return .success(ordered.compactMap(\.self))
        }
        return try outcome.get()
    }
}

private final class StreamSampleOutput: NSObject, SCStreamOutput, Sendable {
    private let windowID: CGWindowID
    private let bounds: CGRect
    private let continuation: AsyncStream<StreamedWindowFrame>.Continuation

    init(
        windowID: CGWindowID,
        bounds: CGRect,
        continuation: AsyncStream<StreamedWindowFrame>.Continuation,
    ) {
        self.windowID = windowID
        self.bounds = bounds
        self.continuation = continuation
    }

    func stream(_ _: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard
            type == .screen,
            let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
            let surface = unsafe CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }
        continuation.yield(
            StreamedWindowFrame(
                windowID: windowID,
                capturedBounds: bounds,
                surface: surface,
            )
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fittedPixelSize(for frame: CGRect, at scale: CGFloat, longestSide: Int?) -> (width: Int, height: Int) {
    let longest = max(frame.width, frame.height) * scale
    let limitFactor = longestSide.flatMap { limit in (limit > 0 && longest > 0) ? CGFloat(limit) / longest : nil } ?? 1
    let factor = scale * min(1, limitFactor)
    return (
        width: max(1, Int((frame.width * factor).rounded())),
        height: max(1, Int((frame.height * factor).rounded())),
    )
}

private func makeRegionConfiguration(
    part: CGRect,
    filter: SCContentFilter,
    across: CGFloat,
    down: CGFloat,
    ignoreShadows: Bool,
) -> SCScreenshotConfiguration {
    let configuration = SCScreenshotConfiguration()
    configuration.showsCursor = false
    configuration.ignoreShadows = ignoreShadows
    configuration.width = max(1, Int((part.width * across).rounded()))
    configuration.height = max(1, Int((part.height * down).rounded()))
    configuration.sourceRect = part.offsetBy(dx: -filter.contentRect.minX, dy: -filter.contentRect.minY)
    return configuration
}
