public import Errors
internal import CasePathsCore
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
internal import CoreVideo
internal import Foundation
public import Imaging
@unsafe @preconcurrency public import IOSurface
@unsafe @preconcurrency public import Metal
internal import PrivateSPI.WindowCapture
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization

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

    public func makeTexture(using queue: ImagingQueue, pixelFormat: MTLPixelFormat? = nil) async throws(DomainError<WindowServerReason>) -> any MTLTexture {
        if let surface {
            do throws(DomainError<ImagingReason>) {
                return try queue.makeTexture(from: surface, pixelFormat: pixelFormat)
            } catch {
                throw DomainError<WindowServerReason>(subject: "window \(windowID) texture", reason: .imaging(error))
            }
        }
        do throws(DomainError<ImagingReason>) {
            let texture = try queue.makeTexture(
                width: max(1, image.width),
                height: max(1, image.height),
                usage: [.shaderRead, .shaderWrite],
                storageMode: .shared,
            )
            _ = try await queue.render(CIImage(cgImage: image), to: texture)
            return texture
        } catch {
            throw DomainError<WindowServerReason>(subject: "window \(windowID) texture", reason: .imaging(error))
        }
    }
}

private final class RetainedSurfaceUse: Sendable {
    let surface: IOSurfaceRef

    init(_ surface: IOSurfaceRef) {
        self.surface = surface
        IOSurfaceIncrementUseCount(surface)
    }

    deinit {
        IOSurfaceDecrementUseCount(surface)
    }
}

public struct StreamedWindowFrame: Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let capturedBounds: CGRect
    public let surface: IOSurfaceRef
    private let retainedUse: RetainedSurfaceUse?

    // --- [INITIALIZATION]

    public init(
        windowID: CGWindowID,
        capturedBounds: CGRect,
        surface: IOSurfaceRef,
    ) {
        self.windowID = windowID
        self.capturedBounds = capturedBounds
        self.surface = surface
        self.retainedUse = nil
    }

    init?(windowID: CGWindowID, capturedBounds: CGRect, sampleBuffer: CMSampleBuffer) {
        guard
            sampleBuffer.dataReadiness == .ready,
            let pixelBuffer = sampleBuffer.imageBuffer,
            let surface = unsafe CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return nil }
        self.windowID = windowID
        self.capturedBounds = capturedBounds
        self.surface = surface
        self.retainedUse = RetainedSurfaceUse(surface)
    }

    // --- [PROJECTIONS]

    public func makeTexture(using queue: ImagingQueue, pixelFormat: MTLPixelFormat? = nil) async throws(DomainError<WindowServerReason>) -> any MTLTexture {
        defer { withExtendedLifetime(retainedUse) {} }
        do throws(DomainError<ImagingReason>) {
            let borrowed = try queue.makeTexture(from: surface, pixelFormat: pixelFormat)
            guard retainedUse != nil else { return borrowed }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: borrowed.pixelFormat,
                width: borrowed.width,
                height: borrowed.height,
                mipmapped: false,
            )
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let owned = queue.device.makeTexture(descriptor: descriptor),
                let command = queue.classicQueue.makeCommandBuffer(),
                let blit = command.makeBlitCommandEncoder()
            else {
                throw DomainError<ImagingReason>(subject: "Streamed window texture", reason: .allocationFailed("texture copy"))
            }
            blit.copy(from: borrowed, to: owned)
            blit.endEncoding()
            try await withContinuation(of: Void.self, throwing: DomainError<ImagingReason>.self) { continuation in
                let pending = Mutex<Continuation<Void, DomainError<ImagingReason>>?>(continuation)
                command.addCompletedHandler { completed in
                    let result: Result<Void, DomainError<ImagingReason>> =
                        (completed.error as NSError?).map { error in
                            .failure(DomainError<ImagingReason>(subject: "Streamed window texture", reason: .renderFailed(error)))
                        } ?? .success(())
                    pending.withLock { slot in slot.take() }?.resume(with: result)
                }
                command.commit()
            }
            return owned
        } catch {
            throw DomainError<WindowServerReason>(subject: "window \(windowID) stream texture", reason: .imaging(error))
        }
    }

    public func makeCGImage(using queue: ImagingQueue) throws(DomainError<ImagingReason>) -> CGImage {
        defer { withExtendedLifetime(retainedUse) {} }
        let cgImage = try queue.createCGImage(from: CIImage(ioSurface: surface))
        rasm_window_image_caching_flags_set(cgImage, cgImageCachingTransient)
        return cgImage
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCaptureSource: Sendable {
    // --- [PROPERTIES]

    package let captureBackingStore: @Sendable ([CGWindowID], WindowCaptureOptions, Int32) -> [CGImage]
    package let captureViaScreenCaptureKit: (@Sendable ([CGWindowID], CGRect?, Double, CaptureRequestOptions) async throws(DomainError<WindowServerReason>) -> CGImage)?
    package let markTransient: @Sendable (CGImage) -> Void

    // --- [INITIALIZATION]

    package init(
        captureBackingStore: @escaping @Sendable ([CGWindowID], WindowCaptureOptions, Int32) -> [CGImage] = { _, _, _ in [] },
        captureViaScreenCaptureKit:
            (@Sendable ([CGWindowID], CGRect?, Double, CaptureRequestOptions) async throws(DomainError<WindowServerReason>) -> CGImage)? = {
                windowIDs,
                _,
                _,
                _ throws(DomainError<WindowServerReason>) in
                throw DomainError<WindowServerReason>(subject: "windows \(windowIDs)", reason: .absent)
            },
        markTransient: @escaping @Sendable (CGImage) -> Void = { _ in },
    ) {
        self.captureBackingStore = captureBackingStore
        self.captureViaScreenCaptureKit = captureViaScreenCaptureKit
        self.markTransient = markTransient
    }

    // --- [LIVE_CAPTURE]

    fileprivate static func liveCaptureBackingStore(
        _ windowIDs: [CGWindowID],
        options: WindowCaptureOptions,
        connectionID: Int32,
    ) -> [CGImage] {
        guard !windowIDs.isEmpty else { return [] }
        let rawImages = rasm_window_capture_backing_store_copy(connectionID, windowIDs.span, options.spi)
        guard let list = rawImages as? [AnyObject] else { return [] }
        return list.compactMap { item in
            unsafe CFGetTypeID(item) == CGImage.typeID ? unsafeDowncast(item, to: CGImage.self) : nil
        }
    }

    fileprivate static func liveMarkTransient(_ image: CGImage) {
        rasm_window_image_caching_flags_set(image, cgImageCachingTransient)
    }

    fileprivate static func liveCaptureScreenshot(
        contentFilter filter: SCContentFilter,
        configuration: SCScreenshotConfiguration,
        subject: String,
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        let output = try await runScreenCaptureKit(subject: subject) {
            try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration)
        }
        guard let image = output.sdrImage ?? output.hdrImage else {
            throw DomainError<WindowServerReason>(subject: subject, reason: .absent)
        }
        return image
    }

    fileprivate static func runScreenCaptureKit<Value>(
        subject: String,
        _ work: () async throws -> Value,
    ) async throws(DomainError<WindowServerReason>) -> Value {
        do {
            return try await work()
        } catch is CancellationError {
            throw DomainError<WindowServerReason>(subject: subject, reason: .cancelled)
        } catch {
            throw DomainError<WindowServerReason>(subject: subject, reason: .foundation(error as NSError))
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

    fileprivate static func startCaptureStream(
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

    private static let sharedImagingQueue = Result { () throws(DomainError<ImagingReason>) -> ImagingQueue in
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw DomainError<ImagingReason>(subject: "Window capture", reason: .allocationFailed("Metal device"))
        }
        return try ImagingQueue(device: device)
    }

    private let connection: ServerConnection
    private let catalog: WindowCatalog
    private let imagingQueue: ImagingQueue?
    private let source: WindowCaptureSource?
    private let policy: CapturePolicy

    // --- [INITIALIZATION]

    public init(
        connection: ServerConnection,
        catalog: WindowCatalog,
        imagingQueue: ImagingQueue? = nil,
        policy: CapturePolicy = .default,
    ) {
        self.connection = connection
        self.catalog = catalog
        self.imagingQueue = imagingQueue
        self.source = nil
        self.policy = policy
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
    ) async throws(DomainError<WindowServerReason>) -> CapturedWindowFrame {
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
                do throws(DomainError<WindowServerReason>) {
                    return try await captureFromScreenCaptureKit(
                        windowID: windowID,
                        childIDs: childIDs,
                        bounds: targetBounds,
                        scale: scale,
                        options: options,
                    )
                } catch let scError where !scError.reason.is(\.cancelled) {
                    do throws(DomainError<WindowServerReason>) {
                        return try captureFromBackingStore(
                            windowID: windowID,
                            childIDs: childIDs,
                            bounds: targetBounds,
                            windows: windows,
                            options: options,
                        )
                    } catch {
                        throw DomainError<WindowServerReason>(subject: "window \(windowID)", reason: .attempts([scError, error]))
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
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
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
        do throws(DomainError<WindowServerReason>) {
            let image = try await WindowCaptureSource.liveCaptureScreenshot(contentFilter: filter, configuration: configuration, subject: subject)
            if policy.markTransientCache {
                markTransient(image)
            }
            return image
        } catch let firstError where firstError.reason.is(\.foundation) && !options.fallbackDisplays.isEmpty {
            let regions: [(filter: SCContentFilter, frame: CGRect)] = options.fallbackDisplays.compactMap { display in
                let intersected = targetFrame.intersection(display.frame)
                return intersected.isEmpty ? nil : (SCContentFilter(display: display, excludingWindows: []), intersected)
            }
            guard !regions.isEmpty else { throw firstError }
            do throws(DomainError<WindowServerReason>) {
                return try await captureRegions(regions, in: targetFrame, options: options, subject: subject)
            } catch let secondError where !secondError.reason.is(\.cancelled) {
                throw DomainError<WindowServerReason>(subject: subject, reason: .attempts([firstError, secondError]))
            }
        }
    }

    public func captureRegions(
        _ parts: [(filter: SCContentFilter, frame: CGRect)],
        in totalFrame: CGRect,
        options: CaptureRequestOptions = .default,
        subject: String = "regions",
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        let density = CGFloat(parts.map(\.filter.pointPixelScale).max() ?? 1)
        let resolved = try await renderRegions(
            parts,
            in: totalFrame,
            density: density,
            options: options,
            subject: subject,
            capture: WindowCaptureSource.liveCaptureScreenshot(contentFilter:configuration:subject:),
        )
        if policy.markTransientCache {
            markTransient(resolved)
        }
        return resolved
    }

    private func renderRegions(
        _ parts: [(filter: SCContentFilter, frame: CGRect)],
        in totalFrame: CGRect,
        density: CGFloat,
        options: CaptureRequestOptions,
        subject: String,
        capture: @escaping @Sendable (SCContentFilter, SCScreenshotConfiguration, String) async throws(DomainError<WindowServerReason>) -> CGImage,
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        guard !parts.isEmpty, totalFrame.width > 0, totalFrame.height > 0 else {
            throw DomainError<WindowServerReason>(subject: subject, reason: .absent)
        }
        let size = fittedPixelSize(for: totalFrame, at: density, longestSide: options.longestSide)
        let across = CGFloat(size.width) / totalFrame.width
        let down = CGFloat(size.height) / totalFrame.height

        let shots = try await captureRegionPartsConcurrently(
            parts,
            across: across,
            down: down,
            ignoreShadows: options.ignoreShadows,
            subject: subject,
            capture: capture,
        )

        if shots.count == 1, let only = shots.first, only.frame == totalFrame {
            return only.image
        }
        guard let composed = Self.compositeRegionImages(shots, in: totalFrame, size: size, ciContext: try renderQueue().ciContext) else {
            throw DomainError<WindowServerReason>(subject: subject, reason: .imaging(DomainError<ImagingReason>(subject: subject, reason: .renderFailed(nil))))
        }
        return composed
    }

    public func streamWindow(_ windowID: CGWindowID, configuration: SCStreamConfiguration = SCStreamConfiguration()) -> AsyncStream<StreamedWindowFrame> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let (stopSignals, stopContinuation) = AsyncStream<Void>.makeStream()
            let task = Task {
                guard let stream = await WindowCaptureSource.startCaptureStream(windowID: windowID, configuration: configuration, continuation: continuation) else {
                    continuation.finish()
                    return
                }
                for await _ in stopSignals { break }
                _ = try? await stream.stopCapture()
            }
            continuation.onTermination = { @Sendable _ in
                stopContinuation.finish()
                task.cancel()
            }
        }
    }

    public func makeTexture(from frame: CapturedWindowFrame) async throws(DomainError<WindowServerReason>) -> any MTLTexture {
        let queue = try renderQueue()
        return try await frame.makeTexture(using: queue)
    }

    public func makeTexture(from frame: StreamedWindowFrame, pixelFormat: MTLPixelFormat? = nil) async throws(DomainError<WindowServerReason>) -> any MTLTexture {
        let queue = try renderQueue()
        return try await frame.makeTexture(using: queue, pixelFormat: pixelFormat)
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
        guard images.count == windowIDs.count, let primary = images.first else { return nil }

        let rootBounds = windows.first { window in window.id == windowIDs.first }?.bounds ?? targetBounds
        guard !targetBounds.isEmpty, images.count > 1 || rootBounds != targetBounds else { return primary }
        let scale: CGFloat = rootBounds.width > 0 ? CGFloat(primary.width) / rootBounds.width : 1
        let size = (
            width: max(1, Int((targetBounds.width * scale).rounded())),
            height: max(1, Int((targetBounds.height * scale).rounded())),
        )
        let parts = zip(windowIDs, images).map { wid, cgImage in
            (image: cgImage, frame: windows.first { window in window.id == wid }?.bounds ?? targetBounds)
        }
        return compositeRegionImages(parts, in: targetBounds, size: size, ciContext: ciContext)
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
            return ci.transformed(by: CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: offsetX - ci.extent.minX * sx, ty: offsetY - ci.extent.minY * sy))
        }

        let composed = layers.dropFirst().reduce(layers[0]) { base, overlay in
            overlay.composited(over: base)
        }
        guard let context = ciContext ?? (try? sharedImagingQueue.get().ciContext) else { return nil }
        let rawSpace = firstPart.image.colorSpace
        let colorSpace = (rawSpace?.model == .rgb ? rawSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)
        return context.createCGImage(composed, from: canvasBounds, format: .RGBA8, colorSpace: colorSpace)
    }

    public static func hasVisibleAlpha(_ image: CGImage, using context: CIContext? = nil) throws(DomainError<WindowServerReason>) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }
        let ciImage = CIImage(cgImage: image)
        let filter = CIFilter.areaMaximumAlpha()
        filter.inputImage = ciImage
        filter.extent = ciImage.extent
        guard let output = filter.outputImage else {
            throw DomainError<WindowServerReason>(subject: "Backing store alpha", reason: .imaging(DomainError<ImagingReason>(subject: "Area maximum alpha", reason: .renderFailed(nil))))
        }
        let activeContext =
            if let context {
                context
            } else {
                switch sharedImagingQueue {
                    case .success(let queue): queue.ciContext
                    case .failure(let error): throw DomainError<WindowServerReason>(subject: "Backing store alpha", reason: .imaging(error))
                }
            }
        var pixel: SIMD4<Float> = .zero
        unsafe activeContext.render(
            output,
            toBitmap: &pixel,
            rowBytes: MemoryLayout<SIMD4<Float>>.size,
            bounds: output.extent,
            format: .RGBAf,
            colorSpace: nil,
        )
        return pixel.w > 0
    }

    // --- [BACKING_STORE]

    private func captureFromBackingStore(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        bounds: CGRect,
        windows: [WindowRecord],
        options: CaptureRequestOptions,
    ) throws(DomainError<WindowServerReason>) -> CapturedWindowFrame {
        let requestedIDs = [windowID] + childIDs
        let captured = connection.withQueryConnection { queryID -> [(CGWindowID, CGImage)] in
            let images = captureBackingStore(requestedIDs, queryID: queryID)
            return if images.count == requestedIDs.count {
                Array(zip(requestedIDs, images))
            } else {
                requestedIDs.compactMap { id in
                    let single = captureBackingStore([id], queryID: queryID)
                    return single.count == 1 ? single.first.map { (id, $0) } : nil
                }
            }
        }
        guard captured.first?.0 == windowID else {
            throw DomainError<WindowServerReason>(subject: "window \(windowID) backing store", reason: .noBackingStore)
        }
        let renderedIDs = captured.map(\.0)
        let images = captured.map(\.1)
        guard
            let composed = Self.compositeWindowImages(
                images,
                windowIDs: renderedIDs,
                windows: windows,
                targetBounds: bounds,
                ciContext: try renderQueue().ciContext,
            )
        else {
            let subject = "window \(windowID) backing store"
            throw DomainError<WindowServerReason>(subject: subject, reason: .imaging(DomainError<ImagingReason>(subject: subject, reason: .renderFailed(nil))))
        }
        if policy.rejectZeroAlphaBackingStore, try !Self.hasVisibleAlpha(composed, using: renderQueue().ciContext) {
            throw DomainError<WindowServerReason>(subject: "window \(windowID) backing store", reason: .noBackingStore)
        }
        let adjusted = try applyCropAndScale(
            to: composed,
            sourceBounds: bounds,
            options: options,
            subject: "window \(windowID) backing store",
        )
        return finalizeFrame(
            windowID: windowID,
            image: adjusted,
            bounds: options.sourceRect ?? bounds,
            childIDs: Array(renderedIDs.dropFirst()),
        )
    }

    // --- [SCREEN_CAPTURE_KIT]

    private func captureFromScreenCaptureKit(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        bounds: CGRect,
        scale: Double,
        options: CaptureRequestOptions,
    ) async throws(DomainError<WindowServerReason>) -> CapturedWindowFrame {
        let captureRect = options.sourceRect ?? (childIDs.isEmpty ? nil : bounds)
        let requestedIDs = [windowID] + childIDs
        let image =
            if let capture = source?.captureViaScreenCaptureKit {
                try await capture(requestedIDs, captureRect, scale, options)
            } else {
                try await captureWindowViaScreenCaptureKit(windowID: windowID, childIDs: childIDs, captureRect: captureRect, scale: scale, options: options)
            }
        return finalizeFrame(
            windowID: windowID,
            image: image,
            bounds: options.sourceRect ?? bounds,
            childIDs: childIDs,
        )
    }

    private func captureWindowViaScreenCaptureKit(
        windowID: CGWindowID,
        childIDs: [CGWindowID],
        captureRect: CGRect?,
        scale: Double,
        options: CaptureRequestOptions,
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        let subject = "SCScreenshotManager(\(windowID))"
        let shareable = try await WindowCaptureSource.runScreenCaptureKit(subject: subject) {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        guard let target = shareable.windows.first(where: { window in window.windowID == windowID }) else {
            throw DomainError<WindowServerReason>(subject: subject, reason: .absent)
        }
        guard !childIDs.isEmpty else {
            let filter = SCContentFilter(desktopIndependentWindow: target)
            let frame = captureRect ?? target.frame
            let configuration = WindowCaptureSource.makeScreenshotConfiguration(
                frame: frame,
                filter: filter,
                scale: scale > 0 ? CGFloat(scale) : CGFloat(filter.pointPixelScale),
                longestSide: options.longestSide,
                ignoreShadows: options.ignoreShadows,
                applySourceRect: captureRect != nil,
            )
            configuration.includeChildWindows = policy.includeChildSheets
            return try await WindowCaptureSource.liveCaptureScreenshot(contentFilter: filter, configuration: configuration, subject: subject)
        }
        let requestedIDs = Set([windowID] + childIDs)
        let included = shareable.windows.filter { window in requestedIDs.contains(window.windowID) && window.isOnScreen }
        guard included.count == requestedIDs.count else {
            throw DomainError<WindowServerReason>(subject: subject, reason: .absent)
        }
        let frame = captureRect ?? included.map(\.frame).reduce(target.frame) { accumulated, frame in accumulated.union(frame) }
        let parts: [(filter: SCContentFilter, frame: CGRect)] = shareable.displays.compactMap { display in
            let intersection = frame.intersection(display.frame)
            return intersection.isEmpty ? nil : (SCContentFilter(display: display, including: included), intersection)
        }
        let density = scale > 0 ? CGFloat(scale) : CGFloat(parts.map(\.filter.pointPixelScale).max() ?? 1)
        return try await renderRegions(
            parts,
            in: frame,
            density: density,
            options: options,
            subject: subject,
        ) { filter, configuration, subject async throws(DomainError<WindowServerReason>) in
            configuration.includeChildWindows = false
            return try await WindowCaptureSource.liveCaptureScreenshot(contentFilter: filter, configuration: configuration, subject: subject)
        }
    }

    // --- [IMAGE_PROCESSING]

    private func applyCropAndScale(
        to image: CGImage,
        sourceBounds: CGRect,
        options: CaptureRequestOptions,
        subject: String,
    ) throws(DomainError<WindowServerReason>) -> CGImage {
        let cropped: CGImage =
            if let targetRect = options.sourceRect, targetRect != sourceBounds, sourceBounds.width > 0, sourceBounds.height > 0 {
                try Self.crop(image, to: targetRect, within: sourceBounds, subject: subject)
            } else {
                image
            }
        guard let longestSide = options.longestSide, longestSide > 0 else { return cropped }
        let queue = try renderQueue()
        do throws(DomainError<ImagingReason>) {
            return try cropped.scaled(longestSide: longestSide, using: queue.ciContext)
        } catch {
            throw DomainError<WindowServerReason>(subject: subject, reason: .imaging(error))
        }
    }

    private static func crop(
        _ image: CGImage,
        to targetRect: CGRect,
        within sourceBounds: CGRect,
        subject: String,
    ) throws(DomainError<WindowServerReason>) -> CGImage {
        let scaleX = CGFloat(image.width) / sourceBounds.width
        let scaleY = CGFloat(image.height) / sourceBounds.height
        let pixelCrop = CGRect(
            x: (targetRect.minX - sourceBounds.minX) * scaleX,
            y: (targetRect.minY - sourceBounds.minY) * scaleY,
            width: targetRect.width * scaleX,
            height: targetRect.height * scaleY,
        ).integral
        guard !pixelCrop.isEmpty, let clipped = image.cropping(to: pixelCrop) else {
            throw DomainError<WindowServerReason>(subject: subject, reason: .absent)
        }
        return clipped
    }

    private func finalizeFrame(
        windowID: CGWindowID,
        image: CGImage,
        bounds: CGRect,
        childIDs: [CGWindowID],
    ) -> CapturedWindowFrame {
        if policy.markTransientCache {
            markTransient(image)
        }
        return CapturedWindowFrame(
            windowID: windowID,
            image: image,
            capturedBounds: bounds,
            childWindowIDs: childIDs,
            surface: nil,
        )
    }

    private func captureBackingStore(_ windowIDs: [CGWindowID], queryID: Int32) -> [CGImage] {
        source?.captureBackingStore(windowIDs, policy.captureOptions, queryID)
            ?? WindowCaptureSource.liveCaptureBackingStore(windowIDs, options: policy.captureOptions, connectionID: queryID)
    }

    private func markTransient(_ image: CGImage) {
        if let source {
            source.markTransient(image)
        } else {
            WindowCaptureSource.liveMarkTransient(image)
        }
    }

    private func renderQueue() throws(DomainError<WindowServerReason>) -> ImagingQueue {
        if let imagingQueue { return imagingQueue }
        do throws(DomainError<ImagingReason>) {
            return try Self.sharedImagingQueue.get()
        } catch {
            throw DomainError<WindowServerReason>(subject: "Window capture", reason: .imaging(error))
        }
    }

    // --- [REGION_CAPTURE]

    private func captureRegionPartsConcurrently(
        _ parts: [(filter: SCContentFilter, frame: CGRect)],
        across: CGFloat,
        down: CGFloat,
        ignoreShadows: Bool,
        subject: String,
        capture: @escaping @Sendable (SCContentFilter, SCScreenshotConfiguration, String) async throws(DomainError<WindowServerReason>) -> CGImage,
    ) async throws(DomainError<WindowServerReason>) -> [(image: CGImage, frame: CGRect)] {
        if parts.count == 1, let only = parts.first {
            let configuration = makeRegionConfiguration(part: only.frame, filter: only.filter, across: across, down: down, ignoreShadows: ignoreShadows)
            return [(try await capture(only.filter, configuration, subject), only.frame)]
        }
        let outcome = await withTaskGroup(of: (Int, Result<(image: CGImage, frame: CGRect), DomainError<WindowServerReason>>).self) {
            group -> Result<[(image: CGImage, frame: CGRect)], DomainError<WindowServerReason>> in
            for (index, part) in parts.enumerated() {
                group.addTask {
                    let configuration = makeRegionConfiguration(part: part.frame, filter: part.filter, across: across, down: down, ignoreShadows: ignoreShadows)
                    let result = await Result { () async throws(DomainError<WindowServerReason>) -> (image: CGImage, frame: CGRect) in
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
    // --- [PROPERTIES]

    private let windowID: CGWindowID
    private let bounds: CGRect
    private let continuation: AsyncStream<StreamedWindowFrame>.Continuation

    // --- [INITIALIZATION]

    init(
        windowID: CGWindowID,
        bounds: CGRect,
        continuation: AsyncStream<StreamedWindowFrame>.Continuation,
    ) {
        self.windowID = windowID
        self.bounds = bounds
        self.continuation = continuation
    }

    // --- [DELEGATE]

    func stream(_ _: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let frame = StreamedWindowFrame(windowID: windowID, capturedBounds: bounds, sampleBuffer: sampleBuffer) else { return }
        continuation.yield(frame)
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
