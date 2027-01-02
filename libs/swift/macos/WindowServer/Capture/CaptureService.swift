internal import Algorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
public import Imaging
public import MacOSSPI
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Processes
package import Rendering
@unsafe @preconcurrency public import ScreenCaptureKit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CaptureService: Sendable {
    public struct Catalog: Sendable {
        let windows: IdentifiedArrayOf<WindowRecord>
        let children: [CGWindowID: [CGWindowID]]
        let owners: [pid_t: Result<ProcessInstance, WindowServerError>]
        var screen: Result<Screen, WindowServerError>?

        init(windows: IdentifiedArrayOf<WindowRecord>, transport: ServerTransport) {
            self.windows = windows
            children = Self.children(of: windows)
            owners = windows.ownerProcesses(using: transport)
        }

        fileprivate static func children(of windows: IdentifiedArrayOf<WindowRecord>) -> [CGWindowID: [CGWindowID]] {
            Dictionary(grouping: windows.lazy.compactMap { row in row.parentID.map { ($0, row.id) } }, by: \.0).mapValues { $0.map(\.1) }
        }

        package static func descendants(of id: CGWindowID, in children: [CGWindowID: [CGWindowID]]) -> some Sequence<CGWindowID> {
            sequence(state: (pending: [id], seen: Set([id]))) { state -> CGWindowID? in
                state.pending.popLast().map { parent in
                    state.pending.append(contentsOf: (children[parent] ?? []).filter { state.seen.insert($0).inserted })
                    return parent
                }
            }.dropFirst()
        }
    }

    public let connection: ServerConnection
    @Init(default: nil) public let imagingQueue: ImagingQueue?
    public var method: CaptureMethod = .automatic
    public var includesChildWindows: Bool = true
    public var marksTransient: Bool = true
    public var rejectsTransparentBackingStore: Bool = true
    public var backingStoreOptions: BackingStoreOptions = [.bestResolution, .ignoreGlobalClipShape]
    public var scheduler: CaptureScheduler = .shared
    @Init(.ignore) var source: WindowCaptureSource = .live

    package static var sharedQueue: Result<ImagingQueue, RenderingError> { Result { () throws(RenderingError) in try Renderer.shared.imageContext() } }

    public var imaging: ImagingQueue { get throws(WindowServerError) { try WindowServerError.catching { try imagingQueue ?? Self.sharedQueue.get() } } }

    private func marking(_ screenshot: Screenshot) -> Screenshot { marksTransient ? screenshot.marked(by: source.markTransient) : screenshot }

    // --- [SELECTION]

    @concurrent public func catalog() async throws(WindowServerError) -> Catalog {
        try WindowServerError.checkCancellation()
        var catalog = try Catalog(windows: connection.windows(reading: []), transport: connection.transport)
        catalog.screen = method == .backingStore ? nil : await Result { () async throws(WindowServerError) in try await Screen(scheduler.shareableContent()) }
        try WindowServerError.checkCancellation()
        return catalog
    }

    private func shot(of family: [WindowRecord], options: CaptureOptions, includingChildren: Bool = false, catalog: Catalog? = nil, applications: [pid_t] = []) throws(WindowServerError) -> Shot {
        let owners = try chain(family.lazy.map(\.ownerPID), applications).uniqued().map { pid throws(WindowServerError) in
            switch catalog {
            case let catalog?: try WindowServerError.require(catalog.owners[pid], or: .noSuchProcess).get()
            case nil: try connection.transport.processInstance(pid)
            }
        }
        return Shot(options: options, includeChildWindows: includingChildren, scheduler: scheduler, family: family, connection: connection, owners: owners)
    }

    private func family(of id: CGWindowID, ownerPID: pid_t?, in catalog: Catalog?) throws(WindowServerError) -> [WindowRecord] {
        let windows =
            switch catalog {
            case let catalog?: catalog.windows
            case nil: try connection.windows(includesChildWindows ? .all : .ids([id]), reading: [])
            }
        let root = try WindowServerError.require(windows[id: id], or: .absent)
        try WindowServerError.require(ownerPID == nil || root.ownerPID == ownerPID, .absent)
        let children = includesChildWindows ? Catalog.descendants(of: id, in: catalog?.children ?? Catalog.children(of: windows)).lazy.compactMap { windows.index(id: $0) }.sorted() : []
        return [root] + children.lazy.map { windows[$0] }
    }

    // --- [CAPTURE]

    package static func first<Value>(
        _ attempt: @autoclosure () async throws(WindowServerError) -> Value, or fallback: @autoclosure () async throws(WindowServerError) -> Value, when retries: (WindowServerError) -> Bool
    ) async throws(WindowServerError) -> Value {
        do throws(WindowServerError) { return try await attempt() } catch where retries(error) && !Task.isCancelled {
            do throws(WindowServerError) { return try await fallback() } catch let refused { throw error.adding([refused]) }
        }
    }

    @concurrent public func captureWindow(
        _ windowID: CGWindowID, region: CGRect? = nil, options: CaptureOptions = CaptureOptions(), catalog: Catalog? = nil, ownerPID: pid_t? = nil
    ) async throws(WindowServerError) -> CapturedWindowFrame {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(region?.isFiniteNonEmpty != false, .init(CGError.illegalArgument))
        try WindowServerError.require(method != .backingStore || options.canUseBackingStore, .refused)
        let family = try family(of: windowID, ownerPID: ownerPID, in: catalog)
        let shot = try shot(of: family, options: options, includingChildren: includesChildWindows && family.count == 1, catalog: catalog)
        func screenCapture() async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect) {
            let screen = await Result { () async throws(WindowServerError) in try await source.screenCaptureKit(catalog?.screen, region, shot) }
            try WindowServerError.checkCancellation()
            return try screen.get()
        }
        let captured =
            switch method {
            case .backingStore: try await backingStore(region: region, shot: shot)
            case .screenCaptureKit, .automatic:
                try await Self.first(try await screenCapture(), or: try await backingStore(region: region, shot: shot)) { error in
                    method == .automatic && options.canUseBackingStore && error.canRetryBackingStore
                }
            }
        try WindowServerError.checkCancellation()
        let screenshot = marking(captured.screenshot)
        return CapturedWindowFrame(windowID: windowID, image: screenshot.image, hdrImage: screenshot.hdrImage, bounds: captured.bounds, children: family.dropFirst().map(\.id))
    }

    public func capture(_ filter: SCContentFilter, configuration: SCScreenshotConfiguration, requiring windows: [SCWindow] = []) async throws(WindowServerError) -> SCScreenshotOutput {
        let (_, required, owners, _) = try await Self.selection(of: .filter(filter, requiring: windows), scheduler: scheduler)
        return try await scheduler.withCapture { () async throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            try Self.requireCurrent(required, owners: owners)
            return try await WindowServerError.catching { try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration) }
        }
    }

    private func backingStore(region: CGRect?, shot: Shot) async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect) {
        try WindowServerError.checkCancellation()
        let shots = try await scheduler.withCapture { () async throws(WindowServerError) -> [(image: CGImage, frame: CGRect)] in
            try connection.withCaptureConnection { (query: Int32) throws(WindowServerError) -> [(image: CGImage, frame: CGRect)] in
                try shot.requireCurrentOwners(using: connection.transport)
                let records = try WindowServerError.require(connection.transport.windows(query, .ids(shot.family.map(\.id)), false, []), or: .unanswered)
                try shot.confirm(IdentifiedArray(records) { first, _ in first })
                return try shot.family.map { window throws(WindowServerError) in
                    try WindowServerError.checkCancellation()
                    let image = try WindowServerError.require(source.backingStore(window.id, backingStoreOptions, query), or: .noBackingStore)
                    return (image, window.bounds)
                }
            }
        }
        let root = try WindowServerError.require(shots.first, or: .noBackingStore)
        let coverage = shots.lazy.map(\.frame).filter(\.isFiniteNonEmpty).reduce(CGRect.null) { joint, frame in joint.union(frame) }
        let viewport = region.map(coverage.intersection) ?? coverage
        let density = try WindowServerError.require(backingPixelScale(for: root.image, in: root.frame), or: .noBackingStore)
        let fitted = try WindowServerError.require(fittedPixelSize(for: viewport, at: shot.options.scale ?? density, longestSide: shot.options.longestSide), or: .init(CGError.illegalArgument))
        let layers = chain(shots.prefix(1), shots.dropFirst().reversed())
        let composed = try composite(layers, in: viewport, size: fitted)
        let alpha = try await rejectsTransparentBackingStore ? maximumAlpha(of: composed, using: imaging.ciContext) : 1
        try WindowServerError.require(alpha > 0, .noBackingStore)
        return (Screenshot(image: composed, hdrImage: nil), viewport)
    }

    public func capture(
        _ regions: [(filter: SCContentFilter, frame: CGRect)], in frame: CGRect, options: CaptureOptions = CaptureOptions(), fallbackDisplays: [SCDisplay] = [], requiring required: [SCWindow] = []
    ) async throws(WindowServerError) -> Screenshot {
        try WindowServerError.checkCancellation()
        let selections = try regions.map { part throws(WindowServerError) in
            let (windows, applications, source) = try part.filter.captureSelection()
            return (region: (filter: part.filter, frame: part.frame, source: source), windows: windows, applications: applications)
        }
        let windows = selections.flatMap(\.windows) + required
        let ids = windows.captureIDs
        let records: IdentifiedArrayOf<WindowRecord> = ids.isEmpty ? [] : try connection.windows(.ids(ids), reading: [])
        let family = try ids.map { id throws(WindowServerError) in try WindowServerError.require(records[id: id], or: .absent) }
        let shot = try shot(of: family, options: options, applications: selections.flatMap(\.applications))
        try shot.confirm(records, selecting: windows)
        let image = try await shot.capture(selections.map(\.region), in: frame, windows: windows, fallbackDisplays: fallbackDisplays)
        try WindowServerError.checkCancellation()
        return marking(image)
    }

    @concurrent public static func captureScreen(
        _ frame: CGRect, options: CaptureOptions = CaptureOptions(ignoresShadows: false), scheduler: CaptureScheduler = .shared, includesChildWindows: Bool = true, marksTransient: Bool = true
    ) async throws(WindowServerError) -> Screenshot {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(frame.isFiniteNonEmpty, .init(CGError.illegalArgument))
        let screenshot = try await Shot(options: options, includeChildWindows: includesChildWindows, scheduler: scheduler).capture(screen: frame)
        try WindowServerError.checkCancellation()
        return marksTransient ? screenshot.marked(by: WindowCaptureSource.live.markTransient) : screenshot
    }

    // --- [RENDERING]

    public func makeTexture(from image: CIImage, pixelFormat: MTLPixelFormat? = nil) async throws(WindowServerError) -> any MTLTexture {
        let queue = try imaging
        return try await WindowServerError.catching { () async throws(any Error) -> any MTLTexture in
            let (bounds, width, height) = try image.extent.finitePixelExtent()
            let role = pixelFormat.flatMap { format in ColorRole.allCases.first { queue.colorContract.pixelFormat(for: $0) == format } } ?? .working
            let texture = try queue.makeTexture(width: width, height: height, role: role, pixelFormat: pixelFormat)
            try await queue.render(image, to: texture, bounds: bounds, role: role)
            return texture
        }
    }
}

public enum CaptureMethod: String, Codable, Sendable, CaseIterable {
    case automatic
    case backingStore
    case screenCaptureKit
}

@MemberwiseInit(.public) public struct CaptureOptions: Sendable {
    public var scale: CGFloat? = nil
    public var longestSide: Int? = nil
    public var ignoresShadows: Bool = true
    public var dynamicRange: SCScreenshotConfiguration.DynamicRange = .sdr
    public var showsCursor: Bool = false
    public var displayIntent: SCScreenshotConfiguration.DisplayIntent? = nil
    public var ignoresClipping: Bool? = nil

    fileprivate var canUseBackingStore: Bool { ignoresShadows && dynamicRange == .sdr && !showsCursor && displayIntent == nil && ignoresClipping == nil }
}

public struct Screenshot: Sendable {
    public let image: CGImage
    public let hdrImage: CGImage?

    fileprivate func marked(by mark: (CGImage) -> Void) -> Self {
        [image, hdrImage].compacted().forEach(mark)
        return self
    }
}

extension Screenshot {
    fileprivate init(joining parts: [(screenshot: Screenshot, frame: CGRect)], in frame: CGRect, size: (width: Int, height: Int, scale: CGFloat)) throws(WindowServerError) {
        image = try composite(parts.lazy.map { part in (image: part.screenshot.image, frame: part.frame) }, in: frame, size: size)
        let high = parts.lazy.compactMap { part in part.screenshot.hdrImage.map { (image: $0, frame: part.frame) } }
        hdrImage = parts.allSatisfy { $0.screenshot.hdrImage != nil } ? try composite(high, in: frame, size: size) : nil
    }
}

public struct CapturedWindowFrame: Sendable {
    public let windowID: CGWindowID
    public let image: CGImage
    public let hdrImage: CGImage?
    public let bounds: CGRect
    public let children: [CGWindowID]
}

extension CaptureService {
    package struct Screen: Sendable {
        private let groups: [CGWindowID: [SCWindow]]
        package let windows: [SCWindow]
        package let displays: [SCDisplay]

        package init(_ content: SCShareableContent) {
            windows = content.windows
            groups = Dictionary(grouping: windows, by: \.windowID)
            displays = content.displays
        }

        package func window(_ id: CGWindowID, ownedBy pid: pid_t) throws(WindowServerError) -> SCWindow? {
            let group = groups[id] ?? []
            let match = group.first { $0.owningApplication?.processID == pid }
            let agrees = group.allSatisfy { candidate in candidate.owningApplication.map { $0.processID == pid && candidate.frame == match?.frame && candidate.isOnScreen == match?.isOnScreen } ?? true
            }
            try WindowServerError.require(agrees, .absent)
            return match
        }
    }
}

struct Shot: Sendable {
    enum Source: Sendable {
        case window(SCWindow)
        case display(CGRect)
    }

    let options: CaptureOptions
    let includeChildWindows: Bool
    let scheduler: CaptureScheduler
    var family: [WindowRecord] = []
    var connection: ServerConnection?
    var owners: [ProcessInstance] = []

    // --- [SELECTION]

    func requireCurrentOwners(using transport: ServerTransport) throws(WindowServerError) {
        let current = try WindowServerError.catching { try owners.allSatisfy { try transport.processInstance($0.pid) == $0 } }
        try WindowServerError.require(current, .noSuchProcess)
    }

    func confirm(_ current: IdentifiedArrayOf<WindowRecord>, selecting windows: [SCWindow] = []) throws(WindowServerError) {
        let unchanged = family.allSatisfy { previous in current[id: previous.id].map(previous.sameCaptureTarget(as:)) == true }
        try WindowServerError.require(unchanged, .absent)
        try windows.requireCurrent { current[id: $0] }
    }

    func capture(in area: CGRect?, using catalog: Result<CaptureService.Screen, WindowServerError>?) async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect) {
        let content =
            switch catalog {
            case let cached?: try cached.get()
            case nil: try await CaptureService.Screen(scheduler.shareableContent())
            }
        let found = try WindowServerError.catching {
            try family.compactMap { record -> SCWindow? in
                switch try content.window(record.id, ownedBy: record.ownerPID) {
                case let window? where !record.matches(window): throw WindowServerError.absent
                case let window: window
                }
            }
        }
        try WindowServerError.require(found.count == family.count, .noBackingStore)
        let coverage = found.reduce(CGRect.null) { joint, window in joint.union(window.frame) }
        let frame = area.map(coverage.intersection) ?? coverage
        try WindowServerError.require(frame.isFiniteNonEmpty, .absent)
        switch found.first {
        case let window? where found.count == 1:
            let filter = SCContentFilter(desktopIndependentWindow: window)
            return (try await capture([(filter, frame, .window(window))], in: frame, windows: found, fallbackDisplays: content.displays), frame)
        case .some where found.allSatisfy(\.isOnScreen) && covers(found.map { $0.frame.intersection(frame) }, on: content.displays):
            let parts = screenRegions(of: frame, on: content.displays) { display in SCContentFilter(display: display, including: found) }
            return (try await capture(parts, in: frame, windows: found), frame)
        case .some: throw .noBackingStore
        case nil: throw .absent
        }
    }

    // --- [SCREENSHOTS]

    func capture(
        _ regions: [(filter: SCContentFilter, frame: CGRect, source: Source)], in frame: CGRect, windows: [SCWindow], density: CGFloat? = nil, fallbackDisplays: [SCDisplay] = []
    ) async throws(WindowServerError) -> Screenshot {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(frame.isFiniteNonEmpty && regions.allSatisfy { $0.frame.isFiniteNonEmpty && frame.contains($0.frame) }, .init(CGError.illegalArgument))
        let scales = regions.lazy.map { $0.filter.pointPixelScale }
        let scale: CGFloat = density ?? options.scale ?? CGFloat(scales.max() ?? Float(1))
        let fitted = try WindowServerError.require(fittedPixelSize(for: frame, at: scale, longestSide: options.longestSide), or: .init(CGError.illegalArgument))
        @Sendable func take(_ region: (filter: SCContentFilter, frame: CGRect, source: Source)) async throws(WindowServerError) -> (screenshot: Screenshot, frame: CGRect) {
            (try await capture(region.filter, region: region.frame, source: region.source, density: fitted.scale, windows: windows, fallbackDisplays: fallbackDisplays), region.frame)
        }
        let shots = try await regions.concurrentMap(take)
        try WindowServerError.checkCancellation()
        return try Screenshot(joining: shots, in: frame, size: fitted)
    }

    func capture(screen region: CGRect) async throws(WindowServerError) -> Screenshot {
        let density = options.scale ?? region.displayScale ?? 1
        let result = try await capture(size: fittedPixelSize(for: region, at: density, longestSide: options.longestSide)) { config in
            try await SCScreenshotManager.captureScreenshot(rect: region, configuration: config)
        }
        return try WindowServerError.require(result, or: .absent)
    }

    private func capture(_ filter: SCContentFilter, region: CGRect, source: Source, density: CGFloat, windows: [SCWindow], fallbackDisplays: [SCDisplay]) async throws(WindowServerError) -> Screenshot
    {
        let (bounds, output) =
            switch source {
            case .window(let window): (window.frame, window.frame)
            case .display(let display): (display, region)
            }
        try WindowServerError.require(bounds.isFiniteNonEmpty && bounds.contains(region), .init(CGError.illegalArgument))
        let size = fittedPixelSize(for: output, at: output == region ? density : CGFloat(filter.pointPixelScale), longestSide: nil)
        let attempt = await Result { () async throws(WindowServerError) in
            try await capture(size: size, windows: windows) { config in
                config.sourceRect = output == region && bounds != region ? region.offsetBy(dx: -bounds.minX, dy: -bounds.minY) : config.sourceRect
                return try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
            }
        }
        let failure: WindowServerError
        switch attempt {
        case .success(let screenshot?) where output == region: return screenshot
        case .success(let screenshot?):
            let fitted = try WindowServerError.require(fittedPixelSize(for: region, at: density, longestSide: nil), or: .init(CGError.illegalArgument))
            return try Screenshot(joining: [(screenshot, output)], in: region, size: fitted)
        case .success(nil): failure = .absent
        case .failure(let error) where error.canRetryBackingStore: failure = error
        case .failure(let error): throw error
        }
        try WindowServerError.checkCancellation()
        switch source {
        case .window(let window) where window.isOnScreen && !fallbackDisplays.isEmpty && covers([region], on: fallbackDisplays):
            let parts = screenRegions(of: region, on: fallbackDisplays) { display in SCContentFilter(display: display, including: [window]) }
            do throws(WindowServerError) { return try await capture(parts, in: region, windows: windows, density: density) } catch { throw failure.adding([error]) }
        default: throw failure
        }
    }

    private func capture(
        size: (width: Int, height: Int, scale: CGFloat)?, windows: [SCWindow] = [], _ acquire: (SCScreenshotConfiguration) async throws(any Error) -> SCScreenshotOutput
    ) async throws(WindowServerError) -> Screenshot? {
        let size = try WindowServerError.require(size, or: .init(CGError.illegalArgument))
        let configuration = SCScreenshotConfiguration()
        (configuration.showsCursor, configuration.ignoreShadows, configuration.dynamicRange) = (options.showsCursor, options.ignoresShadows, options.dynamicRange)
        configuration.ignoreClipping = options.ignoresClipping ?? configuration.ignoreClipping
        configuration.displayIntent = options.displayIntent ?? configuration.displayIntent
        (configuration.includeChildWindows, configuration.width, configuration.height) = (includeChildWindows, size.width, size.height)
        let acquired = await Result { () async throws(WindowServerError) -> SCScreenshotOutput in
            try await scheduler.withCapture { () async throws(WindowServerError) -> SCScreenshotOutput in
                try requireCurrentOwners(using: connection?.transport ?? .live)
                let current: IdentifiedArrayOf<WindowRecord> = try family.isEmpty ? [] : connection?.windows(.ids(family.map(\.id)), reading: []) ?? []
                try confirm(current, selecting: windows)
                return try await WindowServerError.catching { try await acquire(configuration) }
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
        return selected.map { Screenshot(image: $0, hdrImage: high) }
    }
}

struct WindowCaptureSource: Sendable {
    static let live = Self(
        backingStore: { window, options, connection in SLSConnectionID(connection).copyWindowImage(window, options: options) },
        screenCaptureKit: { catalog, area, shot async throws(WindowServerError) in try await shot.capture(in: area, using: catalog) }, markTransient: { image in image.setCachingFlags(.transient) })

    let backingStore: @Sendable (_ window: CGWindowID, _ options: BackingStoreOptions, _ connection: Int32) -> CGImage?
    let screenCaptureKit: @Sendable (Result<CaptureService.Screen, WindowServerError>?, CGRect?, Shot) async throws(WindowServerError) -> (screenshot: Screenshot, bounds: CGRect)
    let markTransient: @Sendable (CGImage) -> Void
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SCContentFilter {
    func captureSelection(requiring required: [SCWindow] = []) throws(WindowServerError) -> (windows: [SCWindow], applications: [pid_t], source: Shot.Source) {
        let display = includedDisplays.first
        let region = Shot.Source.display(display?.frame ?? contentRect)
        switch style {
        case .window:
            let windows = includedWindows
            let first = try WindowServerError.require(windows.first, or: .absent)
            try WindowServerError.require(windows.allSatisfy { $0.owningApplication != nil }, .absent)
            let independent = windows.count == 1 && display == nil && includedApplications.isEmpty
            return (windows + required, [], independent ? .window(first) : region)
        case .application: return (required, includedApplications.map(\.processID), region)
        default: return (required, [], region)
        }
    }
}

extension Array where Element == SCWindow {
    var captureIDs: [CGWindowID] { [CGWindowID](lazy.map(\.windowID).uniqued()) }

    func requireCurrent(_ record: (CGWindowID) -> WindowRecord?) throws(WindowServerError) {
        try WindowServerError.require(allSatisfy { record($0.windowID)?.matches($0) == true }, .absent)
        try WindowServerError.checkCancellation()
    }
}

extension WindowRecord {
    func matches(_ window: SCWindow) -> Bool { id == window.windowID && ownerPID == window.owningApplication?.processID && bounds == window.frame }

    fileprivate func sameCaptureTarget(as current: Self) -> Bool {
        sameOwner(as: current) && bounds == current.bounds && (!hasParentInformation || current.hasParentInformation && parentID == current.parentID)
    }
}

extension CGRect {
    var displayScale: CGFloat? { (try? Display.ids(.intersecting(self)).lazy.map(\.scale).max()).map { CGFloat($0) } }

    package func capturePixels(in frame: CGRect, size: CGSize, aligning alignment: AlignmentOptions) -> (pixels: CGRect, frame: CGRect)? {
        let visible = frame.isFiniteNonEmpty && size.isPositiveFinite ? intersection(frame) : .null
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

private func screenRegions(of frame: CGRect, on displays: [SCDisplay], filter: (SCDisplay) -> SCContentFilter) -> [(filter: SCContentFilter, frame: CGRect, source: Shot.Source)] {
    displays.compactMap { display in
        let shown = frame.intersection(display.frame)
        return shown.isFiniteNonEmpty ? (filter(display), shown, .display(display.frame)) : nil
    }
}

private func covers(_ regions: [CGRect], on displays: [SCDisplay]) -> Bool {
    let requested = CGMutablePath()
    requested.addRects(regions.filter(\.isFiniteNonEmpty))
    let shown = CGMutablePath()
    shown.addRects(displays.map(\.frame))
    return requested.subtracting(shown).isEmpty
}

private func composite(_ layers: some Collection<(image: CGImage, frame: CGRect)>, in frame: CGRect, size: (width: Int, height: Int, scale: CGFloat)) throws(WindowServerError) -> CGImage {
    try WindowServerError.checkCancellation()
    switch layers.first {
    case nil: throw .absent
    case let only? where only.frame == frame && only.image.width == size.width && only.image.height == size.height && layers.dropFirst().isEmpty: return only.image
    case .some:
        let place = CGAffineTransform(scaleX: CGFloat(size.width) / frame.width, y: CGFloat(size.height) / frame.height)
        let canvas = try WindowServerError.require(
            CGContext(width: size.width, height: size.height) { _, chosen in
                unsafe chosen.hasPremultipliedAlpha = true
                return false
            }, or: .rendering(.renderFailed(nil)))
        let visible = layers.lazy.compactMap { layer in
            let extent = CGRect(x: 0, y: 0, width: layer.image.width, height: layer.image.height)
            return frame.capturePixels(in: layer.frame, size: extent.size, aligning: .alignAllEdgesInward).map { crop in
                (image: layer.image, pixels: crop.pixels == extent ? nil : crop.pixels, frame: crop.frame)
            }
        }
        try WindowServerError.require(!visible.isEmpty, .init(CGError.illegalArgument))
        try visible.forEach { layer throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            let image = try layer.pixels.map { pixels throws(WindowServerError) in try WindowServerError.require(layer.image.cropping(to: pixels), or: .rendering(.renderFailed(nil))) }
            let target = layer.frame.flipped(in: frame).applying(place)
            canvas.draw(image ?? layer.image, in: NSIntegralRectWithOptions(target, .alignAllEdgesNearest))
        }
        return try WindowServerError.require(canvas.makeImage(), or: .rendering(.renderFailed(nil)))
    }
}
