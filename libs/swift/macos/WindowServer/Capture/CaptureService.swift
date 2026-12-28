internal import Algorithms
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Processes
public import Rendering
@unsafe @preconcurrency public import ScreenCaptureKit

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
    public var displayIntent: SCScreenshotConfiguration.DisplayIntent? = nil
    public var ignoresClipping: Bool? = nil
}

@MemberwiseInit(.package) public struct Screenshot: Sendable {
    public let image: CGImage
    public let hdrImage: CGImage?
}

@MemberwiseInit(.package) public struct CapturedWindowFrame: Sendable {
    public let windowID: CGWindowID
    public let image: CGImage
    public let hdrImage: CGImage?
    public let bounds: CGRect
    public let children: [CGWindowID]
}

struct Shot: Sendable {
    let options: CaptureOptions
    let includeChildWindows: Bool
    let turns: CaptureTurns
    var catalog: Result<SCShareableContent, WindowServerError>?
    var family: [WindowRecord] = []
    var connection: ServerConnection?
    var owners: [ProcessInstance] = []

    var canUseBackingStore: Bool { options.ignoresShadows && options.dynamicRange == .sdr && !options.showsCursor && options.displayIntent == nil && options.ignoresClipping == nil }

    func capture(windows ids: [CGWindowID], area: CGRect?) async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect) {
        let content =
            switch catalog {
            case .success(let cached)? where try matchesCatalog(cached): cached
            case .failure(let failure)?: throw failure
            case .success?, nil: try await turns.shareableContent()
            }
        let expected = family.keyed(by: \.id).mapValues(\.ownerPID)
        let wanted = Set(ids)
        let found = content.windows.filter { window in wanted.contains(window.windowID) && (expected[window.windowID].map { pid in window.owningApplication?.processID == pid } ?? true) }
        let root = found.first { window in window.windowID == ids.first }
        let coverage = found.map(\.frame).reduce(CGRect.null) { joint, next in joint.union(next) }
        let frame = area.map(coverage.intersection) ?? coverage
        return switch (root, ids.count == 1, found.count == ids.count && found.allSatisfy(\.isOnScreen), frame.isFiniteNonEmpty) {
        case (let root?, true, _, true): (try await capture([(SCContentFilter(desktopIndependentWindow: root), frame)], in: frame, fallbackDisplays: content.displays), frame)
        case (.some, false, true, true) where covers(found.map { $0.frame.intersection(frame) }, on: content.displays):
            (try await capture(screenRegions(of: frame, on: content.displays) { display in SCContentFilter(display: display, including: found) }, in: frame), frame)
        case (.some, false, _, true) where found.count == ids.count: throw .noBackingStore
        case (_, _, false, _)
        where !family.isEmpty && !content.windows.contains(where: { window in expected[window.windowID].flatMap { pid in window.owningApplication.map { $0.processID != pid } } ?? false }):
            throw .noBackingStore
        default: throw .absent
        }
    }

    private func matchesCatalog(_ cached: SCShareableContent) throws(WindowServerError) -> Bool {
        let current = try currentFamily()
        let windows = cached.windows.keyed(by: \.windowID) { _, first, _ in first }
        return !family.isEmpty && current.allSatisfy { record in
            windows[record.id].map { $0.frame == record.bounds && $0.owningApplication?.processID == record.ownerPID } == true
        }
    }

    func capture(_ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, density: CGFloat? = nil, fallbackDisplays: [SCDisplay] = []) async throws(WindowServerError) -> Screenshot {
        try WindowServerError.check(frame.isFiniteNonEmpty && regions.allSatisfy { frame.contains($0.frame) } ? .success : .illegalArgument)
        let fitted =
            switch fittedPixelSize(for: frame, at: density ?? options.scale ?? CGFloat(regions.lazy.map(\.filter.pointPixelScale).max() ?? 1), longestSide: options.longestSide) {
            case let size?: size
            case nil: throw WindowServerError(CGError.illegalArgument)
            }
        let shots: [(screenshot: Screenshot, frame: CGRect)] =
            switch (regions.first, regions.count) {
            case (let first?, 1): [(try await capture(first.filter, region: first.frame, density: fitted.scale, fallbackDisplays: fallbackDisplays), first.frame)]
            default:
                try await regions.concurrentMap { region async throws(WindowServerError) -> (screenshot: Screenshot, frame: CGRect) in
                    (try await capture(region.filter, region: region.frame, density: fitted.scale, fallbackDisplays: fallbackDisplays), region.frame)
                }
            }
        return try Screenshot(joining: shots, in: frame, scale: fitted.scale)
    }

    func capture(screen region: CGRect) async throws(WindowServerError) -> Screenshot {
        let densest = (try? Display.ids(.intersecting(region)))?.map { id in Display.Configuration(reading: id).scale }.max()
        return try await capture(size: fittedPixelSize(for: region, at: options.scale ?? densest.map { scale in CGFloat(scale) } ?? 1, longestSide: options.longestSide)) { config in
            try await SCScreenshotManager.captureScreenshot(rect: region, configuration: config)
        }
    }

    private func capture(_ filter: SCContentFilter, region: CGRect, density: CGFloat, fallbackDisplays: [SCDisplay]) async throws(WindowServerError) -> Screenshot {
        do throws(WindowServerError) { return try await capture(filter, region: region, density: density) } catch
            where filter.style == .window && !fallbackDisplays.isEmpty && !Task.isCancelled && (error.canRetryBackingStore || error == .absent)
        {
            let fallback =
                switch filter.includedWindows.filter(\.isOnScreen) {
                case let windows where !windows.isEmpty && covers([region], on: fallbackDisplays):
                    screenRegions(of: region, on: fallbackDisplays) { display in SCContentFilter(display: display, including: windows) }
                default: throw error
                }
            do throws(WindowServerError) { return try await capture(fallback, in: region, density: density) } catch let refused {
                throw refused == .cancelled ? .cancelled : error.adding([refused])
            }
        }
    }

    private func capture(_ filter: SCContentFilter, region: CGRect, density: CGFloat) async throws(WindowServerError) -> Screenshot {
        let source =
            switch filter.style {
            case .window: filter.includedWindows.first?.frame ?? filter.contentRect
            default: filter.includedDisplays.first?.frame ?? filter.contentRect
            }
        try WindowServerError.check(source.isFiniteNonEmpty && region.isFiniteNonEmpty && source.contains(region) ? .success : .illegalArgument)
        let output = filter.style == .window ? source : region
        let size = fittedPixelSize(for: output, at: output == region ? density : CGFloat(filter.pointPixelScale), longestSide: nil)
        let screenshot = try await capture(size: size, windows: filter.includedWindows) { config in
            switch filter.style {
            case .window: ()
            default:
                config.sourceRect = output == source ? .zero : output.offsetBy(dx: -source.minX, dy: -source.minY)
            }
            return try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        }
        return output == region ? screenshot : try Screenshot(joining: [(screenshot, output)], in: region, scale: density)
    }

    private func capture(
        size: (width: Int, height: Int, scale: CGFloat)?, windows: [SCWindow] = [], _ acquire: (SCScreenshotConfiguration) async throws(any Error) -> SCScreenshotOutput
    ) async throws(WindowServerError) -> Screenshot {
        let (width, height) =
            switch size {
            case let size?: (size.width, size.height)
            case nil: throw WindowServerError(CGError.illegalArgument)
            }
        let configuration = SCScreenshotConfiguration()
        configuration.showsCursor = options.showsCursor
        configuration.ignoreShadows = options.ignoresShadows
        configuration.ignoreClipping = options.ignoresClipping ?? configuration.ignoreClipping
        configuration.displayIntent = options.displayIntent ?? configuration.displayIntent
        configuration.includeChildWindows = includeChildWindows
        configuration.dynamicRange = options.dynamicRange
        configuration.width = width
        configuration.height = height
        let acquired = await Result { () async throws(WindowServerError) -> SCScreenshotOutput in
            try await turns.take { () async throws(WindowServerError) -> SCScreenshotOutput in
                let current = try currentFamily()
                let expected = current.isEmpty ? [:] : windows.keyed(by: \.windowID) { _, first, _ in first }
                switch current.first(where: { record in expected[record.id].map { $0.frame != record.bounds || $0.owningApplication?.processID != record.ownerPID } == true }) {
                case .some: throw .absent
                case nil: return try await WindowServerError.catching { try await acquire(configuration) }
                }
            }
        }
        try WindowServerError.checkCancellation()
        let output = try acquired.get()
        let (selected, high): (CGImage?, CGImage?) =
            switch options.dynamicRange {
            case .sdr: (output.sdrImage, nil)
            case .hdr: (output.hdrImage, nil)
            case .bothSDRAndHDR: (output.sdrImage, output.hdrImage)
            @unknown default: (nil, nil)
            }
        return switch selected {
        case let image?: Screenshot(image: image, hdrImage: high)
        case nil: throw .absent
        }
    }

    func requireCurrentOwners() throws(WindowServerError) {
        switch owners.contains(where: \.hasExited) {
        case true: throw .noSuchProcess
        case false: ()
        }
    }

    private func currentFamily() throws(WindowServerError) -> [WindowRecord] {
        try requireCurrentOwners()
        switch connection {
        case let connection? where !family.isEmpty:
            let records = try connection.windows(.ids(family.map(\.id)), reading: [])
            return try family.map { previous throws(WindowServerError) in
                switch records[id: previous.id] {
                case let current? where previous.sameCaptureTarget(as: current): current
                default: throw .absent
                }
            }
        default: return []
        }
    }
}

extension WindowRecord {
    fileprivate func sameCaptureTarget(as current: Self) -> Bool {
        sameOwner(as: current) && (parentID == nil || current.hasParentInformation && parentID == current.parentID)
    }
}

package struct WindowCaptureSource: Sendable {
    package static let live = Self(
        backingStore: { windows, options, connection in
            let captured = unsafe SLSHWCaptureWindowList?(connection, windows, Int32(windows.count), options.rawValue)?.takeRetainedValue() as? [AnyObject]
            return switch captured {
            case let items? where items.count == windows.count && items.allSatisfy({ CFGetTypeID($0) == CGImage.typeID }): items.map { unsafe unsafeDowncast($0, to: CGImage.self) }
            default: []
            }
        }, screenCaptureKit: { windows, area, shot async throws(WindowServerError) in try await shot.capture(windows: windows, area: area) },
        markTransient: { image in _ = CGImageSetCachingFlags?(image, transientCaching) })

    let backingStore: @Sendable (_ windows: [CGWindowID], _ options: BackingStoreOptions, _ connection: Int32) -> [CGImage]
    let screenCaptureKit: @Sendable (_ windows: [CGWindowID], _ area: CGRect?, _ shot: Shot) async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect)
    let markTransient: @Sendable (CGImage) -> Void
}

@MemberwiseInit(.public) public struct CaptureService: Sendable {
    public struct Catalog: Sendable {
        let windows: IdentifiedArrayOf<WindowRecord>
        var screen: Result<SCShareableContent, WindowServerError>?
        let owners: [pid_t: ProcessInstance]

        init(windows: IdentifiedArrayOf<WindowRecord>) {
            self.windows = windows
            owners = windows.ownerProcesses
        }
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

    private func marking(_ screenshot: Screenshot) -> Screenshot {
        (marksTransient ? [screenshot.image, screenshot.hdrImage] : []).compactMap(\.self).forEach(source.markTransient)
        return screenshot
    }

    // --- [CAPTURE]

    @concurrent public func catalog() async throws(WindowServerError) -> Catalog {
        var catalog = try Catalog(windows: connection.windows(reading: []))
        switch method {
        case .backingStore: break
        case .automatic, .screenCaptureKit: catalog.screen = await Result { () async throws(WindowServerError) in try await turns.shareableContent() }
        }
        return catalog
    }

    @concurrent public func captureWindow(
        _ windowID: CGWindowID, region: CGRect? = nil, options: CaptureOptions = CaptureOptions(), catalog: Catalog? = nil, ownerPID: pid_t? = nil
    ) async throws(WindowServerError) -> CapturedWindowFrame {
        try WindowServerError.checkCancellation()
        let windows =
            switch catalog {
            case let catalog?: catalog.windows
            case nil: try connection.windows(includesChildWindows ? .all : .ids([windowID]), reading: [])
            }
        let root = windows[id: windowID].flatMap { root in ownerPID == nil || ownerPID == root.ownerPID ? root : nil }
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
        case nil: throw .absent
        }
        try WindowServerError.check(region.map(\.isFiniteNonEmpty) != false ? .success : .illegalArgument)
        let children = family.dropFirst().map(\.id)
        let targets = [windowID] + children
        let owners = catalog?.owners ?? family.ownerProcesses
        let shot = Shot(options: options, includeChildWindows: includesChildWindows && children.isEmpty, turns: turns, catalog: catalog?.screen, family: family, connection: connection,
            owners: Set(family.map(\.ownerPID)).compactMap { owners[$0] })
        let captured: (screenshot: Screenshot, bounds: CGRect, children: [CGWindowID]) =
            switch method {
            case .backingStore: try await backingStore(targets, region: region, shot: shot)
            case .screenCaptureKit, .automatic:
                switch (await Result { () async throws(WindowServerError) in try await source.screenCaptureKit(targets, region, shot) }, method) {
                case (.success(let shown), _): (shown.screenshot, shown.bounds, children)
                case (.failure(let error), .automatic) where !Task.isCancelled && shot.canUseBackingStore && error.canRetryBackingStore:
                    switch await Result(catching: { () async throws(WindowServerError) in try await backingStore(targets, region: region, shot: shot) }) {
                    case .success(let stored): stored
                    case .failure(let fallback): throw error.adding([fallback])
                    }
                case (.failure, _) where Task.isCancelled: throw .cancelled
                case (.failure(let error), _): throw error
                }
            }
        try WindowServerError.checkCancellation()
        let screenshot = marking(captured.screenshot)
        return CapturedWindowFrame(windowID: windowID, image: screenshot.image, hdrImage: screenshot.hdrImage, bounds: captured.bounds, children: captured.children)
    }

    private func backingStore(_ ids: [CGWindowID], region: CGRect?, shot: Shot) async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect, children: [CGWindowID]) {
        switch shot.canUseBackingStore {
        case true: ()
        case false: throw .refused
        }
        let shots = try await turns.take { () async throws(WindowServerError) -> [(window: WindowRecord, image: CGImage)] in
            try shot.requireCurrentOwners()
            return try connection.withCaptureConnection { (query: Int32) throws(WindowServerError) -> [(window: WindowRecord, image: CGImage)] in
                let known = shot.family.keyed(by: \.id)
                let observed: [CGWindowID: WindowRecord] =
                    switch connection.transport.windows(query, .ids(ids), false, []) {
                    case let records?: records.keyed(by: \.id) { _, first, _ in first }
                    case nil: throw .unanswered
                    }
                let confirmed = try ids.map { id throws(WindowServerError) in
                    switch observed[id] {
                    case let window? where known[id]?.sameCaptureTarget(as: window) == true: window
                    default: throw .absent
                    }
                }
                return try confirmed.map { window throws(WindowServerError) in
                    let images = source.backingStore([window.id], backingStoreOptions, query)
                    return switch images.first {
                    case let image? where images.count == 1: (window, image)
                    default: throw .noBackingStore
                    }
                }
            }
        }
        let root =
            switch shots.first {
            case let root? where root.window.id == ids.first: root
            default: throw .noBackingStore
            }
        let coverage = shots.map(\.window.bounds).filter(\.isFiniteNonEmpty).reduce(CGRect.null) { joint, frame in joint.union(frame) }
        let viewport = region.map(coverage.intersection) ?? coverage
        let backingScale =
            switch backingPixelScale(for: root.image, in: root.window.bounds) {
            case let scale?: scale
            case nil: throw WindowServerError.noBackingStore
            }
        let fitted =
            switch fittedPixelSize(for: viewport, at: shot.options.scale ?? backingScale, longestSide: shot.options.longestSide) {
            case let size?: size
            case nil: throw WindowServerError(CGError.illegalArgument)
            }
        let layers = chain([root], shots.dropFirst().reversed()).map { window, image in (image: image, frame: window.bounds) }
        let composed = try composite(layers, in: viewport, scale: fitted.scale)
        let alpha = try await rejectsTransparentBackingStore ? maximumAlpha(of: composed, using: imaging.ciContext) : 1
        return switch alpha {
        case let alpha where alpha > 0: (Screenshot(image: composed, hdrImage: nil), viewport, shots.dropFirst().map(\.window.id))
        case _: throw .noBackingStore
        }
    }

    @concurrent public func capture(
        _ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, options: CaptureOptions = CaptureOptions(), fallbackDisplays: [SCDisplay] = []
    ) async throws(WindowServerError) -> Screenshot {
        let shot = Shot(options: options, includeChildWindows: false, turns: turns)
        return marking(try await shot.capture(regions, in: frame, fallbackDisplays: fallbackDisplays))
    }

    @concurrent public static func captureScreen(
        _ frame: CGRect, options: CaptureOptions = CaptureOptions(ignoresShadows: false), turns: CaptureTurns = .shared
    ) async throws(WindowServerError) -> Screenshot {
        try WindowServerError.check(frame.isFiniteNonEmpty ? .success : .illegalArgument)
        let screenshot = try await Shot(options: options, includeChildWindows: true, turns: turns).capture(screen: frame)
        [screenshot.image, screenshot.hdrImage].compactMap(\.self).forEach(WindowCaptureSource.live.markTransient)
        return screenshot
    }

    // --- [RENDERING]

    public func makeTexture(from image: CGImage) async throws(WindowServerError) -> any MTLTexture { try await texture(of: CIImage(cgImage: image)) }

    public func makeTexture(from frame: CapturedWindowFrame, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        try await texture(of: CIImage(cgImage: frame.image), pixelFormat: pixelFormat)
    }

    public func makeTexture(from frame: StreamedWindowFrame, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        try await texture(of: frame.image, pixelFormat: pixelFormat)
    }

    public func makeTexture(
        over frame: StreamedWindowFrame, planeIndex: Int = 0, usage: MTLTextureUsage = .shaderRead
    ) throws(WindowServerError) -> (texture: any MTLTexture, frame: StreamedWindowFrame) {
        let queue = try imaging
        return switch frame.surface {
        case let surface?: (try WindowServerError.catching { try queue.makeTexture(from: surface, planeIndex: planeIndex, usage: usage) }, frame)
        case nil: throw .absent
        }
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
        let image = try await WindowServerError.catching { () async throws(any Error) -> CGImage in try await queue.createCGImage(from: frame.image) }
        return marking(Screenshot(image: image, hdrImage: nil)).image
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

private func backingPixelScale(for image: CGImage, in frame: CGRect) -> CGFloat? {
    let width = CGFloat(image.width)
    let height = CGFloat(image.height)
    let longest = max(width, height) / max(frame.width, frame.height)
    let balanced = (width + height) / (frame.width + frame.height)
    return [longest, balanced].lazy.compactMap { scale in fittedPixelSize(for: frame, at: scale, longestSide: nil) }.first { size in size.width == image.width && size.height == image.height }?.scale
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

private func covers(_ regions: [CGRect], on displays: [SCDisplay]) -> Bool {
    let requested = CGMutablePath()
    requested.addRects(regions.filter(\.isFiniteNonEmpty))
    let shown = CGMutablePath()
    shown.addRects(displays.map(\.frame))
    return requested.subtracting(shown).isEmpty
}

extension Screenshot {
    fileprivate init(joining parts: [(screenshot: Screenshot, frame: CGRect)], in frame: CGRect, scale: CGFloat) throws(WindowServerError) {
        image = try composite(parts.map { part in (part.screenshot.image, part.frame) }, in: frame, scale: scale)
        let high = parts.compactMap { part in part.screenshot.hdrImage.map { ($0, part.frame) } }
        hdrImage = high.count == parts.count ? try composite(high, in: frame, scale: scale) : nil
    }
}

extension CGRect {
    package func capturePixels(in frame: CGRect, size: CGSize, aligning alignment: AlignmentOptions) -> (pixels: CGRect, frame: CGRect)? {
        let visible = intersection(frame)
        switch visible {
        case _ where !visible.isFiniteNonEmpty: return nil
        case frame: return (CGRect(origin: .zero, size: size), frame)
        default:
            let scale = CGAffineTransform(scaleX: size.width / frame.width, y: size.height / frame.height)
            let local = visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let pixels = NSIntegralRectWithOptions(local.applying(scale).intersection(CGRect(origin: .zero, size: size)), alignment)
            return pixels.size.isPositiveFinite ? (pixels, pixels.applying(scale.inverted()).offsetBy(dx: frame.minX, dy: frame.minY)) : nil
        }
    }
}

private func composite(_ layers: [(image: CGImage, frame: CGRect)], in frame: CGRect, scale: CGFloat) throws(WindowServerError) -> CGImage {
    let size = fittedPixelSize(for: frame, at: scale, longestSide: nil)
    switch (layers.first, layers.count, size) {
    case (let only?, 1, let size?) where only.frame == frame && only.image.width == size.width && only.image.height == size.height: return only.image
    case (.some, _, let size?):
        let place = CGAffineTransform(scaleX: CGFloat(size.width) / frame.width, y: CGFloat(size.height) / frame.height)
        let canvas = CGContext(
            width: size.width, height: size.height,
            onResolve: { _, chosen in
                unsafe chosen.hasPremultipliedAlpha = true
                return false
            })
        let visible = layers.compactMap { layer -> (image: CGImage, frame: CGRect)? in
            let size = CGSize(width: layer.image.width, height: layer.image.height)
            return frame.capturePixels(in: layer.frame, size: size, aligning: .alignAllEdgesInward).flatMap { crop in
                crop.frame == layer.frame ? layer : layer.image.cropping(to: crop.pixels).map { image in (image, crop.frame) }
            }
        }
        try WindowServerError.check(visible.isEmpty ? .illegalArgument : .success)
        visible.forEach { layer in
            let target = layer.frame.flippedTopLeft(in: frame).applying(place)
            canvas?.draw(layer.image, in: NSIntegralRectWithOptions(target, .alignAllEdgesNearest))
        }
        return switch canvas?.makeImage() {
        case let image?: image
        case nil: throw .rendering(RenderingError.renderFailed(nil))
        }
    case (nil, _, _): throw .absent
    case (.some, _, nil): throw WindowServerError(CGError.illegalArgument)
    }
}
