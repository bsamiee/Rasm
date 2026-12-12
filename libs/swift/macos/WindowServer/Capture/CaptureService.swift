internal import AsyncAlgorithms
internal import CasePathsCore
package import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
package import CoreMedia
package import Encoding
internal import Foundation
package import Rendering
@unsafe @preconcurrency package import Metal
internal import PrivateSPI
@unsafe @preconcurrency package import ScreenCaptureKit
internal import Desktop
internal import Synchronization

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
    package let info: ScreenFrameInfo
    fileprivate let image: CIImage

    fileprivate init?(_ sample: CMSampleBuffer, info: ScreenFrameInfo) {
        switch sample.isValid && sample.dataReadiness == .ready ? sample.imageBuffer : nil {
        case let buffer?: (self.info, image) = (info, CIImage(cvPixelBuffer: buffer))
        case nil: return nil
        }
    }
}

package struct WindowFrames: AsyncSequence, Sendable {
    package struct Iterator: AsyncIteratorProtocol {
        fileprivate var arrivals: AsyncStream<Result<StreamedWindowFrame, DomainError<WindowServerReason>>>.Iterator

        package mutating func next() async throws(DomainError<WindowServerReason>) -> StreamedWindowFrame? { try await next(isolation: nil) }

        package mutating func next(isolation actor: isolated (any Actor)?) async throws(DomainError<WindowServerReason>) -> StreamedWindowFrame? { try (await arrivals.next(isolation: actor))?.get() }
    }

    fileprivate let arrivals: AsyncStream<Result<StreamedWindowFrame, DomainError<WindowServerReason>>>

    package func makeAsyncIterator() -> Iterator { Iterator(arrivals: arrivals.makeAsyncIterator()) }
}

extension WindowServerReason {
    package var canRetryBackingStore: Bool {
        switch self {
        case .noBackingStore: true
        case .foundation(let error):
            switch (error as? SCStreamError)?.code {
            case .failedToStart, .failedApplicationConnectionInterrupted, .internalError, .noWindowList, .noCaptureSource, .notSupported: true
            default: false
            }
        default: false
        }
    }
}

struct Shot: Sendable {
    // --- [PROPERTIES]

    let scale: CGFloat?
    let longestSide: Int?
    let ignoreShadows: Bool
    let includeChildWindows: Bool
    var dynamicRange: SCScreenshotConfiguration.DynamicRange = .sdr
    var catalog: Result<SCShareableContent, DomainError<WindowServerReason>>?
    var family: [WindowRecord] = []

    // --- [CAPTURE]

    func capture(windows ids: [CGWindowID], area: CGRect?) async throws(DomainError<WindowServerReason>) -> (image: CGImage, bounds: CGRect) {
        let subject = "windows \(ids)"
        let content =
            switch catalog {
            case let catalog?: try catalog.get()
            case nil: try await Self.shareable()
            }
        let owners = Dictionary(family.map { row in (row.id, row.ownerPID) }, uniquingKeysWith: { first, _ in first })
        let wanted = Set(ids)
        let found = content.windows.filter { window in wanted.contains(window.windowID) && (owners[window.windowID].map { pid in window.owningApplication?.processID == pid } ?? true) }
        let root = found.first { window in window.windowID == ids.first }
        let coverage = found.map(\.frame).reduce(CGRect.null) { joint, next in joint.union(next) }
        let frame = area.map(coverage.intersection) ?? coverage
        return switch (root, ids.count == 1, found.count == ids.count && found.allSatisfy(\.isOnScreen), frame.isFiniteNonEmpty) {
        case (let root?, true, _, true): (try await capture([(SCContentFilter(desktopIndependentWindow: root), frame)], in: frame, subject: subject), frame)
        case (.some, false, true, true):
            (try await capture(screenRegions(of: frame, on: content.displays) { display in SCContentFilter(display: display, including: found) }, in: frame, subject: subject), frame)
        case (_, _, false, _)
        where !family.isEmpty && !content.windows.contains(where: { window in owners[window.windowID].flatMap { pid in window.owningApplication.map { $0.processID != pid } } ?? false }):
            throw .init(subject: subject, reason: .noBackingStore)
        default: throw .init(subject: subject, reason: .absent)
        }
    }

    func capture(_ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, subject: String) async throws(DomainError<WindowServerReason>) -> CGImage {
        try DomainError<WindowServerReason>.check(frame.isFiniteNonEmpty && regions.allSatisfy { frame.contains($0.frame) } ? .success : .illegalArgument, subject: subject)
        let fitted = fittedPixelSize(for: frame, at: scale ?? CGFloat(regions.map(\.filter.pointPixelScale).max() ?? 1), longestSide: longestSide)
        let shots: [(image: CGImage, frame: CGRect)] =
            switch (regions.first, regions.count) {
            case (let first?, 1): [(try await capture(first.filter, region: first.frame, density: fitted.scale, subject: subject), first.frame)]
            default:
                try await DomainError<WindowServerReason>.catching(subject: subject) {
                    try await withThrowingTaskGroup(of: (Int, (image: CGImage, frame: CGRect)).self) { group in
                        regions.enumerated().forEach { index, region in
                            group.addTask { (index, (try await capture(region.filter, region: region.frame, density: fitted.scale, subject: subject), region.frame)) }
                        }
                        let shots = try await Dictionary(uniqueKeysWithValues: group)
                        return regions.indices.compactMap { index in shots[index] }
                    }
                }
            }
        return switch (shots.first, composite(shots, in: frame, scale: fitted.scale)) {
        case (.some, let image?): image
        case (nil, _): throw .init(subject: subject, reason: .absent)
        case (.some, nil): throw .init(subject: subject, reason: .imaging(DomainError<ImagingReason>(subject: subject, reason: .renderFailed(nil))))
        }
    }

    static func shareable() async throws(DomainError<WindowServerReason>) -> SCShareableContent {
        try await DomainError<WindowServerReason>.catching(subject: "ScreenCaptureKit") {
            try Task.checkCancellation()
            let content = await Result { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
            try Task.checkCancellation()
            return try content.get()
        }
    }

    func capture(screen region: CGRect, at density: CGFloat, subject: String) async throws(DomainError<WindowServerReason>) -> CGImage {
        let size = fittedPixelSize(for: region, at: scale ?? density, longestSide: longestSide)
        return try await capture(size: size, subject: subject) { config in try await SCScreenshotManager.captureScreenshot(rect: region, configuration: config) }
    }

    private func capture(_ filter: SCContentFilter, region: CGRect, density: CGFloat, subject: String) async throws(DomainError<WindowServerReason>) -> CGImage {
        let source =
            switch filter.style {
            case .window: filter.includedWindows.first?.frame ?? filter.contentRect
            default: filter.includedDisplays.first?.frame ?? filter.contentRect
            }
        try DomainError<WindowServerReason>.check(source.isFiniteNonEmpty && region.isFiniteNonEmpty && source.contains(region) ? .success : .illegalArgument, subject: subject)
        let output = filter.style == .window ? source : region
        let size = fittedPixelSize(for: output, at: density, longestSide: nil)
        let image = try await capture(size: size, subject: subject) { config in
            switch filter.style {
            case .window: break
            default: config.sourceRect = region.offsetBy(dx: -source.minX, dy: -source.minY)
            }
            return try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        }
        return switch output == region ? image : composite([(image, output)], in: region, scale: density) {
        case let cropped?: cropped
        case nil: throw .init(subject: subject, reason: .imaging(DomainError<ImagingReason>(subject: subject, reason: .renderFailed(nil))))
        }
    }

    private func capture(
        size: (width: Int, height: Int, scale: CGFloat), subject: String, _ acquire: (SCScreenshotConfiguration) async throws -> SCScreenshotOutput
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        let configuration = SCScreenshotConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadows = ignoreShadows
        configuration.includeChildWindows = includeChildWindows
        configuration.dynamicRange = dynamicRange
        configuration.width = size.width
        configuration.height = size.height
        let output = try await DomainError<WindowServerReason>.catching(subject: subject) {
            try Task.checkCancellation()
            let output = await Result { try await acquire(configuration) }
            try Task.checkCancellation()
            return try output.get()
        }
        let selected =
            switch dynamicRange {
            case .sdr: output.sdrImage
            case .hdr: output.hdrImage
            case .bothSDRAndHDR: output.hdrImage ?? output.sdrImage
            @unknown default: nil as CGImage?
            }
        return switch selected {
        case let image?: image
        case nil: throw .init(subject: subject, reason: .absent)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct WindowCaptureSource: Sendable {
    let backingStore: @Sendable (_ windows: [CGWindowID], _ options: WindowCaptureOptions, _ connection: Int32) -> [CGImage]
    let screenCaptureKit: @Sendable (_ windows: [CGWindowID], _ area: CGRect?, _ shot: Shot) async throws(DomainError<WindowServerReason>) -> (image: CGImage, bounds: CGRect)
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

    private enum Lifetime: Sendable {
        case running
        case ended(DomainError<WindowServerReason>?)
    }

    private let terminal = Mutex<Lifetime>(.running)
    private let subject: String
    private let sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)?
    private let output = AsyncStream<Result<StreamedWindowFrame, DomainError<WindowServerReason>>>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var frames: WindowFrames { WindowFrames(arrivals: output.stream) }

    init(subject: String, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)?) {
        self.subject = subject
        self.sound = sound
    }

    // --- [DELEGATE]

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            switch ScreenFrameInfo(sample) {
            case let info? where info.status == .complete || info.status == .started:
                switch StreamedWindowFrame(sample, info: info) {
                case let frame?:
                    terminal.withLock { state in
                        switch state {
                        case .running: output.continuation.yield(.success(frame))
                        case .ended: break
                        }
                    }
                case nil: finish(DomainError(subject: subject, reason: .absent))
                }
            default: break
            }
        case .audio, .microphone: sound?(sample, type)
        @unknown default: break
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) { finish((error as? SCStreamError)?.code == .userStopped ? nil : DomainError(subject: subject, error)) }

    @discardableResult func finish(_ reason: DomainError<WindowServerReason>? = nil) -> DomainError<WindowServerReason>? {
        terminal.withLock { state in
            switch state {
            case .ended(let failure): return failure
            case .running:
                state = .ended(reason)
                switch reason {
                case let failure?: output.continuation.yield(.failure(failure))
                case nil: break
                }
                output.continuation.finish()
                return reason
            }
        }
    }
}

package struct CaptureService: Sendable {
    // --- [TYPES]

    package struct Catalog: Sendable {
        let windows: [WindowRecord]
        let screen: Result<SCShareableContent, DomainError<WindowServerReason>>?
    }

    // --- [PROPERTIES]

    private static let sharedQueue = Result { () throws(DomainError<ImagingReason>) -> ImagingQueue in
        let renderer = try DomainError<ImagingReason>.catching(subject: "window capture", as: ImagingReason.metalPipeline) { () throws(DomainError<MetalPipelineReason>) in try Renderer.shared }
        return try renderer.imageContext()
    }

    let connection: ServerConnection
    private let queue: Result<ImagingQueue, DomainError<ImagingReason>>
    private let method: CaptureMethod
    private let includeChildSheets: Bool
    private let marksTransient: Bool
    private let rejectsTransparentBackingStore: Bool
    private let backingStoreOptions: WindowCaptureOptions
    private let source: WindowCaptureSource

    package init(
        connection: ServerConnection, imagingQueue: ImagingQueue? = nil, method: CaptureMethod = .automatic, includeChildSheets: Bool = true,
        backingStoreOptions: WindowCaptureOptions = [.bestResolution, .ignoreGlobalClipShape], marksTransient: Bool = true, rejectsTransparentBackingStore: Bool = true,
        source: WindowCaptureSource = .live
    ) {
        self.connection = connection
        self.queue = imagingQueue.map { queue in .success(queue) } ?? Self.sharedQueue
        self.method = method
        self.includeChildSheets = includeChildSheets
        self.backingStoreOptions = backingStoreOptions
        self.marksTransient = marksTransient
        self.rejectsTransparentBackingStore = rejectsTransparentBackingStore
        self.source = source
    }

    private var imaging: ImagingQueue {
        get throws(DomainError<WindowServerReason>) { try DomainError<WindowServerReason>.catching(subject: "window capture", as: WindowServerReason.imaging, queue.get) }
    }

    // --- [CAPTURE]

    @concurrent package func catalog() async -> Catalog {
        let windows = connection.windows(reading: [])
        let screen =
            switch method {
            case .backingStore: Optional<Result<SCShareableContent, DomainError<WindowServerReason>>>.none
            case .automatic, .screenCaptureKit: await Result(catching: Shot.shareable)
            }
        return Catalog(windows: windows, screen: screen)
    }

    @concurrent package func captureWindow(
        _ windowID: CGWindowID, scale: CGFloat? = nil, region: CGRect? = nil, longestSide: Int? = nil, ignoreShadows: Bool = true, dynamicRange: SCScreenshotConfiguration.DynamicRange = .sdr,
        catalog: Catalog? = nil, ownerPID: pid_t? = nil
    ) async throws(DomainError<WindowServerReason>) -> (image: CGImage, bounds: CGRect, children: [CGWindowID]) {
        let subject = "window \(windowID)"
        try DomainError<WindowServerReason>.catching(subject: subject, Task.checkCancellation)
        let windows = catalog?.windows ?? connection.windows(reading: [])
        let root = windows.first { window in window.id == windowID && (ownerPID.map { $0 == window.ownerPID } ?? true) }
        let family: [WindowRecord] =
            switch root {
            case let root? where includeChildSheets:
                Array(
                    sequence(first: (level: [root], seen: Set([windowID]))) { [children = Dictionary(grouping: windows, by: \.parentID)] frontier in
                        let next = frontier.level.flatMap { parent in children[parent.id] ?? [] }.filter { next in !frontier.seen.contains(next.id) }
                        return next.isEmpty ? nil : (next, frontier.seen.union(next.map(\.id)))
                    }.lazy.flatMap(\.level))
            case let root?: [root]
            case nil where ownerPID != nil: throw .init(subject: subject, reason: .absent)
            case nil: []
            }
        let joint = family.map(\.bounds).filter { frame in !frame.isEmpty }.reduce(CGRect.null) { joint, frame in joint.union(frame) }
        let bounds = joint.isNull ? root?.bounds ?? .zero : joint
        let viewport = region.map { region in bounds.isEmpty ? region : region.intersection(bounds) } ?? bounds
        try DomainError<WindowServerReason>.check(
            region.map(\.isFiniteNonEmpty) != false && (region == nil || viewport.isFiniteNonEmpty) ? .success : .illegalArgument, subject: "capture region of \(subject)")
        let children = family.dropFirst().map(\.id)
        let shot = Shot(
            scale: scale, longestSide: longestSide, ignoreShadows: ignoreShadows, includeChildWindows: includeChildSheets && children.isEmpty, dynamicRange: dynamicRange, catalog: catalog?.screen,
            family: family)
        let captured: (image: CGImage, bounds: CGRect, children: [CGWindowID]) =
            switch method {
            case .backingStore: try backingStore([windowID] + children, family: family, bounds: bounds, viewport: viewport, shot: shot, subject: subject)
            case .screenCaptureKit, .automatic:
                switch (await Result { () async throws(DomainError<WindowServerReason>) in try await source.screenCaptureKit([windowID] + children, region, shot) }, method) {
                case (.success(let screenshot), _): (screenshot.image, screenshot.bounds, children)
                case (.failure(let error), .automatic) where !Task.isCancelled && ignoreShadows && dynamicRange == .sdr && error.reason.canRetryBackingStore:
                    try DomainError<WindowServerReason>.catching(subject: subject, as: { (fallback: DomainError<WindowServerReason>) in .attempts([error, fallback]) }) {
                        () throws(DomainError<WindowServerReason>) in try backingStore([windowID] + children, family: family, bounds: bounds, viewport: viewport, shot: shot, subject: subject)
                    }
                case (.failure, _) where Task.isCancelled: throw .init(subject: subject, reason: .cancelled)
                case (.failure(let error), _): throw error
                }
            }
        try DomainError<WindowServerReason>.catching(subject: subject, Task.checkCancellation)
        (marksTransient ? source.markTransient : nil)?(captured.image)
        return captured
    }

    @concurrent package func capture(
        _ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, scale: CGFloat? = nil, longestSide: Int? = nil, ignoreShadows: Bool = true,
        dynamicRange: SCScreenshotConfiguration.DynamicRange = .sdr, subject: String = "screen regions"
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        let shot = Shot(scale: scale, longestSide: longestSide, ignoreShadows: ignoreShadows, includeChildWindows: false, dynamicRange: dynamicRange)
        let image = try await shot.capture(regions, in: frame, subject: subject)
        (marksTransient ? source.markTransient : nil)?(image)
        return image
    }

    @concurrent package static func captureScreen(
        _ frame: CGRect, scale: CGFloat, longestSide: Int? = nil, dynamicRange: SCScreenshotConfiguration.DynamicRange = .sdr, subject: String = "screen"
    ) async throws(DomainError<WindowServerReason>) -> CGImage {
        try DomainError<WindowServerReason>.check(frame.isFiniteNonEmpty ? .success : .illegalArgument, subject: subject)
        let shot = Shot(scale: nil, longestSide: longestSide, ignoreShadows: false, includeChildWindows: true, dynamicRange: dynamicRange)
        let image = try await shot.capture(screen: frame, at: scale, subject: subject)
        WindowCaptureSource.live.markTransient(image)
        return image
    }

    package func streamWindow<Value: Sendable>(
        _ windowID: CGWindowID, configuration configured: SCStreamConfiguration? = nil, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil,
        consume: (WindowFrames) async throws(DomainError<WindowServerReason>) -> Value
    ) async throws(DomainError<WindowServerReason>) -> Value {
        let subject = "SCStream(\(windowID))"
        let content = try await Shot.shareable()
        let window: SCWindow =
            switch content.windows.first(where: { window in window.windowID == windowID }) {
            case let window?: window
            case nil: throw .init(subject: subject, reason: .absent)
            }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration =
            configured
            ?? {
                let configuration = SCStreamConfiguration()
                let dimensions = fittedPixelSize(for: filter.contentRect, at: CGFloat(filter.pointPixelScale), longestSide: nil)
                configuration.width = dimensions.width
                configuration.height = dimensions.height
                return configuration
            }()
        let types: [SCStreamOutputType] = [.screen] + (configuration.capturesAudio ? [.audio] : []) + (configuration.captureMicrophone ? [.microphone] : [])
        try DomainError<WindowServerReason>.check(types.count == 1 || sound != nil ? .success : .illegalArgument, subject: subject)
        try DomainError<WindowServerReason>.catching(subject: subject, Task.checkCancellation)
        let output = StreamOutput(subject: subject, sound: sound)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let receiving = DispatchQueue(label: subject, qos: .userInteractive)
        let attachments = types.map { type in
            Result { () throws(DomainError<WindowServerReason>) -> SCStreamOutputType in
                try DomainError<WindowServerReason>.catching(subject: subject) { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: receiving) }
                return type
            }
        }
        let result = await Result { () async throws(DomainError<WindowServerReason>) -> Value in
            _ = try attachments.map { attached throws(DomainError<WindowServerReason>) in try attached.get() }
            try await DomainError<WindowServerReason>.catching(subject: subject) {
                try Task.checkCancellation()
                try await stream.startCapture()
                try Task.checkCancellation()
            }
            let value = try await consume(output.frames)
            try DomainError<WindowServerReason>.catching(subject: subject, Task.checkCancellation)
            return value
        }
        let teardown = await withTaskCancellationShield {
            let stopped = await Result { () async throws(DomainError<WindowServerReason>) in
                switch stream.isCapturing {
                case true:
                    try await DomainError<WindowServerReason>.catching(subject: subject) {
                        do { try await stream.stopCapture() } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !stream.isCapturing {}
                    }
                case false: break
                }
            }
            let detached = attachments.compactMap { try? $0.get() }.compactMap { type in
                switch Result(catching: { () throws(DomainError<WindowServerReason>) in
                    try DomainError<WindowServerReason>.catching(subject: subject) { try stream.removeStreamOutput(output, type: type) }
                }) {
                case .success: nil as DomainError<WindowServerReason>?
                case .failure(let failure): failure
                }
            }
            return [stopped[case: \.failure], output.finish()].compactMap(\.self) + detached
        }
        let failures =
            switch result {
            case .success: teardown
            case .failure(let error): [error] + teardown.filter { $0 != error }
            }
        return switch (failures.first, failures.count) {
        case (nil, _): try result.get()
        case (let failure?, 1): throw failure
        case (.some, _): throw .init(subject: subject, reason: .attempts(failures))
        }
    }

    // --- [RENDERING]

    package func makeTexture(from image: CGImage) async throws(DomainError<WindowServerReason>) -> any MTLTexture { try await texture(of: CIImage(cgImage: image)) }

    package func makeTexture(from frame: StreamedWindowFrame) async throws(DomainError<WindowServerReason>) -> any MTLTexture { try await texture(of: frame.image) }

    package func makeImage(from frame: StreamedWindowFrame) throws(DomainError<WindowServerReason>) -> CGImage {
        let queue = try imaging
        let image = try DomainError<WindowServerReason>.catching(subject: "window stream image", as: WindowServerReason.imaging) { () throws(DomainError<ImagingReason>) -> CGImage in
            try queue.createCGImage(from: frame.image)
        }
        (marksTransient ? source.markTransient : nil)?(image)
        return image
    }

    private func texture(of image: CIImage) async throws(DomainError<WindowServerReason>) -> any MTLTexture {
        let queue = try imaging
        return try await DomainError<WindowServerReason>.catching(subject: "window texture", as: WindowServerReason.imaging) { () async throws(DomainError<ImagingReason>) -> any MTLTexture in
            let texture = try queue.makeTexture(width: Int(image.extent.width), height: Int(image.extent.height))
            try await queue.render(image, to: texture)
            return texture
        }
    }

    // --- [BACKING_STORE]

    private func backingStore(
        _ ids: [CGWindowID], family: [WindowRecord], bounds: CGRect, viewport: CGRect, shot: Shot, subject: String
    ) throws(DomainError<WindowServerReason>) -> (image: CGImage, bounds: CGRect, children: [CGWindowID]) {
        let label = "\(subject) backing store"
        switch (shot.ignoreShadows, shot.dynamicRange) {
        case (true, .sdr): break
        default: throw .init(subject: label, reason: .refused)
        }
        try DomainError<WindowServerReason>.check(viewport.isFiniteNonEmpty ? .success : .illegalArgument, subject: label)
        let shots = connection.withQueryConnection { (query: Int32) -> [(id: CGWindowID, image: CGImage)] in
            let batch = source.backingStore(ids, backingStoreOptions, query)
            return batch.count == ids.count
                ? zip(ids, batch).map { id, image in (id, image) } : ids.flatMap { id in source.backingStore([id], backingStoreOptions, query).prefix(1).map { image in (id, image) } }
        }
        let layers = shots.map { shot in (image: shot.image, frame: family.first { window in window.id == shot.id }?.bounds ?? bounds) }
        let backingScale: CGFloat =
            switch (shots.first?.id == ids.first, layers.first) {
            case (true, let root?): root.frame.width > 0 ? CGFloat(root.image.width) / root.frame.width : 1
            case (false, _), (true, nil): throw .init(subject: label, reason: .noBackingStore)
            }
        let fitted = fittedPixelSize(for: viewport, at: shot.scale ?? backingScale, longestSide: shot.longestSide)
        let composed: CGImage =
            switch composite(layers, in: viewport, scale: fitted.scale) {
            case let image?: image
            case nil: throw .init(subject: label, reason: .imaging(DomainError<ImagingReason>(subject: label, reason: .renderFailed(nil))))
            }
        let alpha = try (rejectsTransparentBackingStore ? maximumAlpha(of: composed, using: imaging.ciContext) : 1)
        return switch alpha {
        case let alpha where alpha > 0: (composed, viewport, shots.dropFirst().map(\.id))
        case _: throw .init(subject: label, reason: .noBackingStore)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func fittedPixelSize(for frame: CGRect, at scale: CGFloat, longestSide: Int?) -> (width: Int, height: Int, scale: CGFloat) {
    let density = scale.isFinite && scale > 0 ? scale : 1
    let longest = max(frame.width, frame.height)
    let fitted = min(density, longestSide.flatMap { limit in limit > 0 && longest > 0 && longest.isFinite ? CGFloat(limit) / longest : nil } ?? density)
    return (max(1, Int(exactly: (frame.width * fitted).rounded()) ?? 0), max(1, Int(exactly: (frame.height * fitted).rounded()) ?? 0), fitted)
}

private func maximumAlpha(of image: CGImage, using context: CIContext) -> Float {
    let probe = CIFilter.areaMaximumAlpha()
    probe.inputImage = CIImage(cgImage: image)
    probe.extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    var peak = SIMD4<Float>.zero
    _ = probe.outputImage.map { output in unsafe context.render(output, toBitmap: &peak, rowBytes: MemoryLayout<SIMD4<Float>>.size, bounds: output.extent, format: .RGBAf, colorSpace: nil) }
    return peak.w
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
    switch (layers.first, layers.count) {
    case (let only?, 1) where only.frame == frame && only.image.width == size.width && only.image.height == size.height: return only.image
    case (let base?, _):
        let floating = layers.contains { layer in layer.image.bitsPerComponent > 8 || layer.image.colorSpace.map(CGColorSpaceUsesExtendedRange) == true }
        let wide = layers.contains { layer in layer.image.colorSpace?.isWideGamutRGB == true }
        let color =
            switch (floating, wide && layers.count > 1) {
            case (true, _): CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
            case (false, true): CGColorSpace(name: CGColorSpace.displayP3)
            case (false, false): base.image.colorSpace.flatMap { space in space.model == .rgb ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
            }
        let bitmap = floating ? CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little) : CGBitmapInfo(alpha: .premultipliedLast)
        return color.flatMap { space in unsafe CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: floating ? 32 : 8, bytesPerRow: 0, space: space, bitmapInfo: bitmap) }
            .flatMap { canvas in
                layers.forEach { layer in
                    let target = layer.frame.flippedTopLeft(in: frame).applying(place)
                    let x = target.minX.rounded()
                    let y = target.minY.rounded()
                    canvas.draw(layer.image, in: CGRect(x: x, y: y, width: target.maxX.rounded() - x, height: target.maxY.rounded() - y))
                }
                return canvas.makeImage()
            }
    case (nil, _): return nil
    }
}
