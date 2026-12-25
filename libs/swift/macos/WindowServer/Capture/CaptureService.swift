internal import CasePathsCore
public import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
public import CoreMedia
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let transientCaching: UInt32 = 2

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaptureMethod: String, Codable, Sendable, CaseIterable {
    case automatic
    case backingStore
    case screenCaptureKit
}

@MemberwiseInit(.public) public struct BackingStoreOptions: OptionSet, Sendable {
    public static let bestResolution = Self(rawValue: 1 << 8)
    public static let ignoreGlobalClipShape = Self(rawValue: 1 << 11)

    public let rawValue: UInt32
}

@MemberwiseInit(.public) public struct CaptureOptions: Sendable {
    public var scale: CGFloat? = nil
    public var longestSide: Int? = nil
    public var ignoresShadows: Bool = true
    public var dynamicRange: SCScreenshotConfiguration.DynamicRange = .sdr
    public var showsCursor: Bool = false
}

@MemberwiseInit(.package) public struct CapturedWindowFrame: Sendable {
    public let windowID: CGWindowID
    public let image: CGImage
    public let bounds: CGRect
    public let children: [CGWindowID]
}

@dynamicMemberLookup struct Shot: Sendable {
    let options: CaptureOptions
    let includeChildWindows: Bool
    let turns: CaptureTurns
    var catalog: Result<SCShareableContent, WindowServerError>?
    var family: [WindowRecord] = []

    subscript<Value>(dynamicMember path: KeyPath<CaptureOptions, Value>) -> Value { options[keyPath: path] }

    func capture(windows ids: [CGWindowID], area: CGRect?) async throws(WindowServerError) -> (image: CGImage, bounds: CGRect) {
        let content =
            switch catalog {
            case let catalog?: try catalog.get()
            case nil: try await turns.shareableContent()
            }
        let owners = Dictionary(family.map { row in (row.id, row.ownerPID) }, uniquingKeysWith: { first, _ in first })
        let wanted = Set(ids)
        let found = content.windows.filter { window in wanted.contains(window.windowID) && (owners[window.windowID].map { pid in window.owningApplication?.processID == pid } ?? true) }
        let root = found.first { window in window.windowID == ids.first }
        let coverage = found.map(\.frame).reduce(CGRect.null) { joint, next in joint.union(next) }
        let frame = area.map(coverage.intersection) ?? coverage
        return switch (root, ids.count == 1, found.count == ids.count && found.allSatisfy(\.isOnScreen), frame.isFiniteNonEmpty) {
        case (let root?, true, _, true): (try await capture([(SCContentFilter(desktopIndependentWindow: root), frame)], in: frame, fallbackDisplays: content.displays), frame)
        case (.some, false, true, true): (try await capture(screenRegions(of: frame, on: content.displays) { display in SCContentFilter(display: display, including: found) }, in: frame), frame)
        case (_, _, false, _)
        where !family.isEmpty && !content.windows.contains(where: { window in owners[window.windowID].flatMap { pid in window.owningApplication.map { $0.processID != pid } } ?? false }):
            throw .noBackingStore
        default: throw .absent
        }
    }

    func capture(_ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, density: CGFloat? = nil, fallbackDisplays: [SCDisplay] = []) async throws(WindowServerError) -> CGImage {
        try WindowServerError.check(frame.isFiniteNonEmpty && regions.allSatisfy { frame.contains($0.frame) } ? .success : .illegalArgument)
        let fitted =
            switch fittedPixelSize(for: frame, at: density ?? self.scale ?? CGFloat(regions.lazy.map(\.filter.pointPixelScale).max() ?? 1), longestSide: self.longestSide) {
            case let size?: size
            case nil: throw WindowServerError(CGError.illegalArgument)
            }
        let shots: [(image: CGImage, frame: CGRect)] =
            switch (regions.first, regions.count) {
            case (let first?, 1): [(try await capture(first.filter, region: first.frame, density: fitted.scale, fallbackDisplays: fallbackDisplays), first.frame)]
            default:
                try await regions.concurrentMap { region async throws(WindowServerError) -> (image: CGImage, frame: CGRect) in
                    (try await capture(region.filter, region: region.frame, density: fitted.scale, fallbackDisplays: fallbackDisplays), region.frame)
                }
            }
        return switch (shots.first, composite(shots, in: frame, scale: fitted.scale)) {
        case (.some, let image?): image
        case (nil, _): throw .absent
        case (.some, nil): throw .rendering(RenderingError.renderFailed(nil))
        }
    }

    func capture(screen region: CGRect) async throws(WindowServerError) -> CGImage {
        let densest = (try? Display.ids(.intersecting(region)))?.map { id in Display.Configuration(reading: id).scale }.max()
        return try await capture(size: fittedPixelSize(for: region, at: self.scale ?? densest.map { scale in CGFloat(scale) } ?? 1, longestSide: self.longestSide)) { config in
            try await SCScreenshotManager.captureScreenshot(rect: region, configuration: config)
        }
    }

    private func capture(_ filter: SCContentFilter, region: CGRect, density: CGFloat, fallbackDisplays: [SCDisplay]) async throws(WindowServerError) -> CGImage {
        do throws(WindowServerError) { return try await capture(filter, region: region, density: density) } catch
            where filter.style == .window && !fallbackDisplays.isEmpty && !Task.isCancelled && (error.canRetryBackingStore || error == .absent)
        {
            let windows = filter.includedWindows.filter(\.isOnScreen)
            let fallback = windows.isEmpty ? [] : screenRegions(of: region, on: fallbackDisplays) { display in SCContentFilter(display: display, including: windows) }
            switch fallback.first {
            case nil: throw error
            case .some:
                do throws(WindowServerError) { return try await capture(fallback, in: region, density: density) } catch let refused {
                    throw refused == .cancelled ? .cancelled : error.adding([refused])
                }
            }
        }
    }

    private func capture(_ filter: SCContentFilter, region: CGRect, density: CGFloat) async throws(WindowServerError) -> CGImage {
        let source =
            switch filter.style {
            case .window: filter.includedWindows.first?.frame ?? filter.contentRect
            default: filter.includedDisplays.first?.frame ?? filter.contentRect
            }
        try WindowServerError.check(source.isFiniteNonEmpty && region.isFiniteNonEmpty && source.contains(region) ? .success : .illegalArgument)
        let output = filter.style == .window ? source : region
        let size = fittedPixelSize(for: output, at: density, longestSide: nil)
        let image = try await capture(size: size) { config in
            switch filter.style {
            case .window: ()
            default:
                config.sourceRect = output == source ? .zero : output.offsetBy(dx: -source.minX, dy: -source.minY)
                config.ignoreClipping = ignoresShadows
            }
            return try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        }
        return switch output == region ? image : composite([(image, output)], in: region, scale: density) {
        case let cropped?: cropped
        case nil: throw .rendering(RenderingError.renderFailed(nil))
        }
    }

    private func capture(
        size: (width: Int, height: Int, scale: CGFloat)?, _ acquire: (SCScreenshotConfiguration) async throws(any Error) -> SCScreenshotOutput
    ) async throws(WindowServerError) -> CGImage {
        let (width, height) =
            switch size {
            case let size?: (size.width, size.height)
            case nil: throw WindowServerError(CGError.illegalArgument)
            }
        let configuration = SCScreenshotConfiguration()
        configuration.showsCursor = self.showsCursor
        configuration.ignoreShadows = self.ignoresShadows
        configuration.includeChildWindows = includeChildWindows
        configuration.dynamicRange = self.dynamicRange
        configuration.width = width
        configuration.height = height
        let acquired = await Result { () async throws(WindowServerError) -> SCScreenshotOutput in
            try await turns.take { () async throws(WindowServerError) -> SCScreenshotOutput in try await WindowServerError.catching { try await acquire(configuration) } }
        }
        try WindowServerError.checkCancellation()
        let output = try acquired.get()
        let selected =
            switch self.dynamicRange {
            case .sdr: output.sdrImage
            case .hdr: output.hdrImage
            case .bothSDRAndHDR: output.hdrImage ?? output.sdrImage
            @unknown default: nil as CGImage?
            }
        return switch selected {
        case let image?: image
        case nil: throw .absent
        }
    }
}

package struct WindowCaptureSource: Sendable {
    package static let live = Self(
        backingStore: { windows, options, connection in
            ((unsafe SLSHWCaptureWindowList?(connection, windows, Int32(windows.count), options.rawValue)?.takeRetainedValue() as? [AnyObject]) ?? []).compactMap { item in
                unsafe CFGetTypeID(item) == CGImage.typeID ? unsafeDowncast(item, to: CGImage.self) : nil
            }
        }, screenCaptureKit: { windows, area, shot async throws(WindowServerError) in try await shot.capture(windows: windows, area: area) },
        markTransient: { image in _ = CGImageSetCachingFlags?(image, transientCaching) })

    let backingStore: @Sendable (_ windows: [CGWindowID], _ options: BackingStoreOptions, _ connection: Int32) -> [CGImage]
    let screenCaptureKit: @Sendable (_ windows: [CGWindowID], _ area: CGRect?, _ shot: Shot) async throws(WindowServerError) -> (image: CGImage, bounds: CGRect)
    let markTransient: @Sendable (CGImage) -> Void
}

@MemberwiseInit(.internal) private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    private enum Lifetime: Sendable {
        case running
        case ended(WindowServerError?)
    }

    private let terminal = Mutex<Lifetime>(.running)
    @Init(.internal) private let scope: StreamedWindowFrame.Scope
    @Init(.internal) private let sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)?
    private let output = ThrowingStream<StreamedWindowFrame, WindowServerError>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var frames: ThrowingStream<StreamedWindowFrame, WindowServerError> { output.stream }

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let acceptsSamples = terminal.withLock { state in
            switch state {
            case .running: true
            case .ended: false
            }
        }
        switch (type, acceptsSamples) {
        case (.screen, true) where sample.isValid && sample.dataReadiness == .ready:
            switch ScreenFrameInfo(sample) {
            case let info? where info.status == .complete || info.status == .started:
                do throws(WindowServerError) {
                    let frame = try StreamedWindowFrame(sample, info: info, scope: scope)
                    terminal.withLock { state in
                        switch state {
                        case .running: output.continuation.yield(frame)
                        case .ended: ()
                        }
                    }
                } catch { finish(error) }
            default: ()
            }
        case (.audio, true), (.microphone, true): sound?(sample, type)
        default: ()
        }
    }

    func stream(_: SCStream, didStopWithError error: any Error) { finish((error as? SCStreamError)?.code == .userStopped ? nil : WindowServerError(error)) }

    @discardableResult func finish(_ reason: WindowServerError? = nil) -> WindowServerError? {
        terminal.withLock { state in
            switch state {
            case .ended(let failure): return failure
            case .running:
                state = .ended(reason)
                output.continuation.finish(throwing: reason)
                return reason
            }
        }
    }

    func disconnect(from stream: SCStream, types: [SCStreamOutputType], receiving: DispatchQueue) async -> [WindowServerError] {
        let stopped: WindowServerError?
        do {
            switch stream.isCapturing {
            case true: try await stream.stopCapture()
            case false: ()
            }
            stopped = nil
        } catch let error as SCStreamError where error.code == .attemptToStopStreamState && !stream.isCapturing { stopped = nil } catch { stopped = .init(error) }
        let detached = types.compactMap { type -> WindowServerError? in
            do {
                try stream.removeStreamOutput(self, type: type)
                return nil
            } catch { return .init(error) }
        }
        let ended = finish()
        await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in receiving.async { drained.resume() } }
        return [stopped, ended].compactMap(\.self) + detached
    }
}

@MemberwiseInit(.public) public struct CaptureService: Sendable {
    public struct Catalog: Sendable {
        let windows: IdentifiedArrayOf<WindowRecord>
        let screen: Result<SCShareableContent, WindowServerError>?
    }

    private static let sharedQueue = Result { () throws(RenderingError) -> ImagingQueue in try Renderer.shared.imageContext() }

    public let connection: ServerConnection
    @Init(default: nil) public let imagingQueue: ImagingQueue?
    public var method: CaptureMethod = .automatic
    public var includesChildWindows: Bool = true
    public var marksTransient: Bool = true
    public var rejectsTransparentBackingStore: Bool = true
    public var backingStoreOptions: BackingStoreOptions = [.bestResolution, .ignoreGlobalClipShape]
    public var turns: CaptureTurns = .shared
    @Init(.ignore) package var source: WindowCaptureSource = .live

    private var imaging: ImagingQueue { get throws(WindowServerError) { try WindowServerError.catching { try (imagingQueue.map(Result.success) ?? Self.sharedQueue).get() } } }

    private func marking(_ image: CGImage) -> CGImage {
        (marksTransient ? source.markTransient : nil)?(image)
        return image
    }

    // --- [CAPTURE]

    @concurrent public func catalog() async -> Catalog {
        let windows = connection.windows(reading: [])
        let screen =
            switch method {
            case .backingStore: Optional<Result<SCShareableContent, WindowServerError>>.none
            case .automatic, .screenCaptureKit: await Result { () async throws(WindowServerError) in try await turns.shareableContent() }
            }
        return Catalog(windows: windows, screen: screen)
    }

    @concurrent public func captureWindow(
        _ windowID: CGWindowID, region: CGRect? = nil, options: CaptureOptions = CaptureOptions(), catalog: Catalog? = nil, ownerPID: pid_t? = nil
    ) async throws(WindowServerError) -> CapturedWindowFrame {
        try WindowServerError.checkCancellation()
        let windows = catalog?.windows ?? connection.windows(reading: [])
        let root = windows.first { window in window.id == windowID && (ownerPID.map { $0 == window.ownerPID } ?? true) }
        let family: [WindowRecord]
        switch root {
        case let root? where includesChildWindows:
            let children = Dictionary(grouping: windows, by: \.parentID)
            let levels = sequence(first: (level: [root], seen: Set([windowID]))) { frontier in
                let next = frontier.level.flatMap { children[$0.id] ?? [] }.filter { !frontier.seen.contains($0.id) }
                return next.isEmpty ? nil : (next, frontier.seen.union(next.map(\.id)))
            }
            let descendants = Set(levels.dropFirst().lazy.flatMap(\.level).map(\.id))
            family = [root] + windows.filter { descendants.contains($0.id) }
        case let root?: family = [root]
        case nil where ownerPID != nil: throw .absent
        case nil: family = []
        }
        let joint = family.map(\.bounds).filter { frame in !frame.isEmpty }.reduce(CGRect.null) { joint, frame in joint.union(frame) }
        let bounds = joint.isNull ? root?.bounds ?? .zero : joint
        let viewport = region.map { region in bounds.isEmpty ? region : region.intersection(bounds) } ?? bounds
        try WindowServerError.check(region.map(\.isFiniteNonEmpty) != false && (region == nil || viewport.isFiniteNonEmpty) ? .success : .illegalArgument)
        let children = family.dropFirst().map(\.id)
        let shot = Shot(options: options, includeChildWindows: includesChildWindows && children.isEmpty, turns: turns, catalog: catalog?.screen, family: family)
        let captured: (image: CGImage, bounds: CGRect, children: [CGWindowID]) =
            switch method {
            case .backingStore: try await backingStore([windowID] + children, family: family, bounds: bounds, viewport: viewport, shot: shot)
            case .screenCaptureKit, .automatic:
                switch (await Result { () async throws(WindowServerError) in try await source.screenCaptureKit([windowID] + children, region, shot) }, method) {
                case (.success(let screenshot), _): (screenshot.image, screenshot.bounds, children)
                case (.failure(let error), .automatic) where !Task.isCancelled && options.ignoresShadows && options.dynamicRange == .sdr && error.canRetryBackingStore:
                    switch await Result(catching: { () async throws(WindowServerError) in try await backingStore([windowID] + children, family: family, bounds: bounds, viewport: viewport, shot: shot)
                        })
                    {
                    case .success(let stored): stored
                    case .failure(let fallback): throw error.adding([fallback])
                    }
                case (.failure, _) where Task.isCancelled: throw .cancelled
                case (.failure(let error), _): throw error
                }
            }
        try WindowServerError.checkCancellation()
        return CapturedWindowFrame(windowID: windowID, image: marking(captured.image), bounds: captured.bounds, children: captured.children)
    }

    private func backingStore(
        _ ids: [CGWindowID], family: [WindowRecord], bounds: CGRect, viewport: CGRect, shot: Shot
    ) async throws(WindowServerError) -> (image: CGImage, bounds: CGRect, children: [CGWindowID]) {
        switch (shot.ignoresShadows, shot.dynamicRange, shot.showsCursor) {
        case (true, .sdr, false): ()
        default: throw .refused
        }
        try WindowServerError.check(viewport.isFiniteNonEmpty ? .success : .illegalArgument)
        let shots = try await turns.take { () async throws(WindowServerError) -> [(id: CGWindowID, image: CGImage)] in
            try connection.withCaptureConnection { (query: Int32) throws(WindowServerError) -> [(id: CGWindowID, image: CGImage)] in
                let knownOwners = Dictionary(family.map { ($0.id, $0.ownerPID) }, uniquingKeysWith: { first, _ in first })
                let observed = knownOwners.isEmpty ? [] : connection.transport.windows(query, ids, []) ?? []
                let actualOwners = Dictionary(observed.map { ($0.id, $0.ownerPID) }, uniquingKeysWith: { first, _ in first })
                let confirmed = ids.filter { id in knownOwners[id].map { actualOwners[id] == $0 } ?? true }
                switch confirmed.first {
                case let root? where root == ids.first: ()
                case .some, nil: throw .absent
                }
                let batch = source.backingStore(confirmed, backingStoreOptions, query)
                return batch.count == confirmed.count
                    ? zip(confirmed, batch).map { id, image in (id, image) } : confirmed.flatMap { id in source.backingStore([id], backingStoreOptions, query).prefix(1).map { image in (id, image) } }
            }
        }
        let root =
            switch shots.first {
            case let root? where root.id == ids.first: root.image
            default: throw .noBackingStore
            }
        let rootFrame = family.first?.bounds ?? bounds
        let density = (across: CGFloat(root.width) / max(1, rootFrame.width), down: CGFloat(root.height) / max(1, rootFrame.height))
        let backingScale =
            switch abs(density.across - density.down) <= max(density.across, density.down) * 0.08 {
            case true: density.across
            case false: throw WindowServerError.noBackingStore
            }
        let fitted =
            switch fittedPixelSize(for: viewport, at: shot.scale ?? backingScale, longestSide: shot.longestSide) {
            case let size?: size
            case nil: throw WindowServerError(CGError.illegalArgument)
            }
        let images = Dictionary(shots.dropFirst().map { ($0.id, $0.image) }, uniquingKeysWith: { first, _ in first })
        let layers = [(image: root, frame: rootFrame)] + family.dropFirst().reversed().compactMap { window in images[window.id].map { (image: $0, frame: window.bounds) } }
        let composed: CGImage =
            switch composite(layers, in: viewport, scale: fitted.scale) {
            case let image?: image
            case nil: throw .rendering(RenderingError.renderFailed(nil))
            }
        let alpha = try await rejectsTransparentBackingStore ? maximumAlpha(of: composed, using: imaging.ciContext) : 1
        return switch alpha {
        case let alpha where alpha > 0: (composed, viewport, shots.dropFirst().map(\.id))
        case _: throw .noBackingStore
        }
    }

    @concurrent public func capture(
        _ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, options: CaptureOptions = CaptureOptions(), fallbackDisplays: [SCDisplay] = []
    ) async throws(WindowServerError) -> CGImage {
        let shot = Shot(options: options, includeChildWindows: false, turns: turns)
        return marking(try await shot.capture(regions, in: frame, fallbackDisplays: fallbackDisplays))
    }

    @concurrent public static func captureScreen(
        _ frame: CGRect, options: CaptureOptions = CaptureOptions(ignoresShadows: false), turns: CaptureTurns = .shared
    ) async throws(WindowServerError) -> CGImage {
        try WindowServerError.check(frame.isFiniteNonEmpty ? .success : .illegalArgument)
        let image = try await Shot(options: options, includeChildWindows: true, turns: turns).capture(screen: frame)
        WindowCaptureSource.live.markTransient(image)
        return image
    }

    public static func stream<Value: Sendable>(
        _ windowID: CGWindowID, configuration: SCStreamConfiguration? = nil, turns: CaptureTurns = .shared, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil,
        prepare: (SCStream) throws(any Error) -> Void = { _ in }, consume: (ThrowingStream<StreamedWindowFrame, WindowServerError>) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        switch try await turns.shareableContent().windows.first(where: { window in window.windowID == windowID }) {
        case let window?: try await stream(SCContentFilter(desktopIndependentWindow: window), configuration: configuration, turns: turns, sound: sound, prepare: prepare, consume: consume)
        case nil: throw .absent
        }
    }

    public static func stream<Value: Sendable>(
        _ filter: SCContentFilter, configuration configured: SCStreamConfiguration? = nil, turns: CaptureTurns = .shared, sound: (@Sendable (CMSampleBuffer, SCStreamOutputType) -> Void)? = nil,
        prepare: (SCStream) throws(any Error) -> Void = { _ in }, consume: (ThrowingStream<StreamedWindowFrame, WindowServerError>) async throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let scope: StreamedWindowFrame.Scope =
            switch filter.style == .window ? filter.includedWindows.first : nil {
            case let window?: .window(window.windowID, initialBounds: window.frame)
            case nil: .region(filter.contentRect)
            }
        let configuration = configured ?? SCStreamConfiguration()
        switch (configured, fittedPixelSize(for: filter.contentRect, at: CGFloat(filter.pointPixelScale), longestSide: nil)) {
        case (nil, let size?): (configuration.width, configuration.height, configuration.queueDepth) = (size.width, size.height, 8)
        case (nil, nil): throw WindowServerError(CGError.illegalArgument)
        case (.some, _): ()
        }
        let types: [SCStreamOutputType] = [.screen] + (configuration.capturesAudio ? [.audio] : []) + (configuration.captureMicrophone ? [.microphone] : [])
        try WindowServerError.check(types.count == 1 || sound != nil ? .success : .illegalArgument)
        try WindowServerError.checkCancellation()
        let output = StreamOutput(scope: scope, sound: sound)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let receiving = DispatchQueue(label: "SCStream", qos: .userInteractive)
        let attachments = types.map { type in Result { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: receiving) }.map { type } }
        let result = await Result { () async throws(WindowServerError) -> Value in
            try WindowServerError.catching {
                try attachments.forEach { attachment in _ = try attachment.get() }
                try prepare(stream)
            }
            try WindowServerError.checkCancellation()
            try await turns.take { () async throws(WindowServerError) in try await WindowServerError.catching { try await stream.startCapture() } }
            try WindowServerError.checkCancellation()
            let value = try await consume(output.frames)
            try WindowServerError.checkCancellation()
            return value
        }
        let attached = attachments.compactMap { attachment in attachment[case: \.success] }
        let teardown = await withTaskCancellationShield { await output.disconnect(from: stream, types: attached, receiving: receiving) }
        let failures =
            switch result {
            case .success: teardown
            case .failure(let error): [error] + teardown.filter { $0 != error }
            }
        return switch WindowServerError(failures) {
        case nil: try result.get()
        case let failure?: throw failure
        }
    }

    // --- [RENDERING]

    public func makeTexture(from image: CGImage) async throws(WindowServerError) -> any MTLTexture { try await texture(of: CIImage(cgImage: image)) }

    public func makeTexture(from frame: CapturedWindowFrame, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        try await texture(of: CIImage(cgImage: frame.image), pixelFormat: pixelFormat)
    }

    public func makeTexture(from frame: StreamedWindowFrame, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        try await texture(of: frame.image, pixelFormat: pixelFormat)
    }

    private func texture(of image: CIImage, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        let queue = try imaging
        return try await WindowServerError.catching { () async throws(any Error) -> any MTLTexture in
            let bounds = image.extent.integral
            let width = Int(bounds.width)
            let height = Int(bounds.height)
            let format = pixelFormat ?? queue.colorContract.pixelFormat(for: .working)
            let role = ColorRole.allCases.first { queue.colorContract.pixelFormat(for: $0) == format } ?? .working
            let texture: any MTLTexture =
                switch pixelFormat {
                case let pixelFormat? where pixelFormat != queue.colorContract.pixelFormat(for: role):
                    try { () throws(RenderingError) -> any MTLTexture in
                        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
                        descriptor.storageMode = .private
                        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
                        return switch queue.device.makeTexture(descriptor: descriptor) {
                        case let texture?: texture
                        case nil: throw .unavailable(.texture(width: width, height: height))
                        }
                    }()
                default: try queue.makeTexture(width: width, height: height, role: role)
                }
            try await queue.render(image, to: texture, bounds: bounds, role: role)
            return texture
        }
    }

    public func makeImage(from frame: StreamedWindowFrame) async throws(WindowServerError) -> CGImage {
        let queue = try imaging
        return marking(try await WindowServerError.catching { () async throws(any Error) -> CGImage in try await queue.createCGImage(from: frame.image) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowServerError {
    package var isCircuitOpen: Bool { errors.contains { failure in failure.is(\.circuitOpen) } }

    package var canRetryBackingStore: Bool {
        switch self {
        case .noBackingStore: true
        case .aggregate(let attempts): !attempts.isEmpty && attempts.allSatisfy(\.canRetryBackingStore)
        case .foundation(let error):
            switch (error as? SCStreamError)?.code {
            case .failedToStart, .failedApplicationConnectionInterrupted, .internalError, .noWindowList, .noCaptureSource, .notSupported: true
            default: false
            }
        default: false
        }
    }
}

public func fittedPixelSize(for frame: CGRect, at scale: CGFloat, longestSide: Int?) -> (width: Int, height: Int, scale: CGFloat)? {
    let density = scale.isFinite && scale > 0 ? scale : 1
    let longest = max(frame.width, frame.height)
    let fitted = min(density, longestSide.flatMap { limit in limit > 0 && longest > 0 && longest.isFinite ? CGFloat(limit) / longest : nil } ?? density)
    return switch (frame.isFiniteNonEmpty, Int(exactly: (frame.width * fitted).rounded()), Int(exactly: (frame.height * fitted).rounded())) {
    case (true, let width?, let height?): (max(1, width), max(1, height), fitted)
    default: nil
    }
}

private func maximumAlpha(of image: CGImage, using context: CIContext) async throws(WindowServerError) -> Float {
    let probe = CIFilter.areaMaximumAlpha()
    probe.inputImage = CIImage(cgImage: image)
    probe.extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    return switch probe.outputImage {
    case let output?: try await WindowServerError.catching { try await context.floatPixels(of: output, in: output.extent).first?.w ?? 0 }
    case nil: 0
    }
}

private func screenRegions(of frame: CGRect, on displays: [SCDisplay], filter: (SCDisplay) -> SCContentFilter) -> [(filter: SCContentFilter, frame: CGRect)] {
    displays.compactMap { display in
        let shown = frame.intersection(display.frame)
        return shown.isEmpty ? nil : (filter(display), shown)
    }
}

private func composite(_ layers: [(image: CGImage, frame: CGRect)], in frame: CGRect, scale: CGFloat) -> CGImage? {
    let size = fittedPixelSize(for: frame, at: scale, longestSide: nil)
    switch (layers.first, layers.count, size) {
    case (let only?, 1, let size?) where only.frame == frame && only.image.width == size.width && only.image.height == size.height: return only.image
    case (let base?, _, let size?):
        let place = CGAffineTransform(scaleX: CGFloat(size.width) / frame.width, y: CGFloat(size.height) / frame.height)
        let floating = layers.contains { layer in layer.image.bitsPerComponent > 8 || layer.image.colorSpace.map(CGColorSpaceUsesExtendedRange) == true }
        let wide = layers.contains { layer in layer.image.colorSpace?.isWideGamutRGB == true }
        let integral = (bits: 8, info: CGBitmapInfo(alpha: .premultipliedLast))
        let (color, layout): (CGColorSpace?, (bits: Int, info: CGBitmapInfo)) =
            switch (floating, wide && layers.count > 1) {
            case (true, _): (CGColorSpace(name: CGColorSpace.extendedLinearSRGB), (32, CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little)))
            case (false, true): (CGColorSpace(name: CGColorSpace.displayP3), integral)
            case (false, false): (base.image.colorSpace.flatMap { space in space.model == .rgb ? space : nil } ?? CGColorSpace(name: CGColorSpace.sRGB), integral)
            }
        return color.flatMap { space in unsafe CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: layout.bits, bytesPerRow: 0, space: space, bitmapInfo: layout.info) }
            .flatMap { canvas in
                layers.forEach { layer in
                    let target = layer.frame.flippedTopLeft(in: frame).applying(place)
                    let x = target.minX.rounded()
                    let y = target.minY.rounded()
                    canvas.draw(layer.image, in: CGRect(x: x, y: y, width: target.maxX.rounded() - x, height: target.maxY.rounded() - y))
                }
                return canvas.makeImage()
            }
    default: return nil
    }
}
