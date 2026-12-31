internal import AppKit
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import ImageIO
public import Imaging
internal import Rendering
internal import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public final class WallpaperPaletteService: Sendable {
    private struct Request: Hashable, Sendable {
        let configuration: Display.Configuration?
        let generation: UInt64
    }

    private struct Sample: Sendable {
        let configuration: Display.Configuration?
        let taken: Duration
        let windowID: CGWindowID?
        let palette: ImagePalette
    }

    private struct Inspection: Sendable {
        let windows: [CGWindowID]
        let latest: UInt64
        let generation: UInt64
        let connection: ServerConnection

        func findsWallpaper() -> Bool {
            do throws(WindowServerError) {
                let rows = try connection.windows(.ids(windows), reading: [])
                return rows.count != windows.count || rows.contains(where: \.isWallpaper)
            } catch { return true }
        }
    }

    private enum Step<Value: Sendable>: Sendable {
        case ready(Value)
        case inspect(Inspection)
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var samples: [Display.ID?: Sample] = [:]
        var active = 0
        var changes: [CGWindowID: UInt64] = [:]
        var latest: UInt64 = 0
        var inspected: UInt64 = 0
        var connection: ServerConnection?

        var invalidated: Self { State(generation: generation &+ 1) }

        private var pruned: Self {
            var next = self
            next.changes = changes.filter { _, change in active > 0 || (!samples.isEmpty && change > inspected) }
            next.connection = next.changes.isEmpty ? nil : connection
            return next
        }

        // --- [WINDOW_CHANGES]

        mutating func notice(_ id: CGWindowID, change: WindowServerEvent.Change, on source: ServerConnection) {
            let isTracked =
                switch change {
                case .created, .shown, .titleChanged, .addedToSpace: active > 0 || !samples.isEmpty
                case .moved, .resized, .reordered, .hidden, .removedFromSpace, .destroyed: active > 0
                }
            let capacity = source.windowAccess.processes?.policy.windowCacheCapacity ?? 0
            let fits = (connection ?? source) === source && (changes[id] != nil || changes.count < capacity)
            let isSource = samples.values.contains { sample in sample.windowID == id }
            latest &+= 1
            changes[id] = isTracked ? latest : changes[id]
            connection = isTracked ? source : connection
            self = isSource || (isTracked && !fits) ? invalidated : self
        }

        var inspection: Inspection? {
            let windows = changes.filter { _, change in change > inspected }.map(\.key)
            return connection.flatMap { connection in windows.isEmpty ? nil : Inspection(windows: windows, latest: latest, generation: generation, connection: connection) }
        }

        mutating func conclude(_ inspection: Inspection, changed: Bool) {
            let isCurrent = inspection.generation == generation
            inspected = isCurrent ? max(inspected, inspection.latest) : inspected
            self = isCurrent && changed ? invalidated : pruned
        }

        // --- [EXTRACTIONS]

        mutating func begin(_ request: Request) throws(WindowServerError) -> UInt64 {
            try WindowServerError.require(generation == request.generation && WallpaperPaletteService.isCurrent(request.configuration) && !Task.isCancelled, .cancelled)
            active += 1
            return latest
        }

        mutating func publish(_ sample: Sample?, from windowID: CGWindowID?, for id: Display.ID?, startedAt start: UInt64) -> Bool {
            let isOutdated = (windowID.flatMap { window in changes[window] } ?? 0) > start
            let isNewest = samples[id].map { held in held.taken <= sample?.taken ?? held.taken } ?? true
            samples[id] = isNewest ? sample : samples[id]
            self = isOutdated ? invalidated : self
            return !isOutdated
        }

        mutating func finish(_ request: Request) {
            active -= generation == request.generation ? 1 : 0
            self = pruned
        }
    }

    private let elapsed: @Sendable () -> Duration
    private let read: @Sendable (Display?) async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?)
    private let readings = SharedTasks<Request, ImagePalette?, WindowServerError>()
    private let state = Mutex(State())

    package init(
        clock: some Clock<Duration> = ContinuousClock(),
        read: @escaping @Sendable (Display?) async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?)
    ) {
        let start = clock.now
        (elapsed, self.read) = ({ start.duration(to: clock.now) }, read)
    }

    public convenience init(capture: CaptureService, swatchCount: Int = 5) {
        self.init(
            read: { display throws(WindowServerError) in
                let configuration = display?.configuration
                let renderer = try capture.imagingQueue.map { queue throws(WindowServerError) in try WindowServerError.catching { try Renderer.shared(for: queue.device) } }
                let pictured: Result<ImagePalette?, RenderingError> =
                    switch await Self.picture(on: configuration) {
                    case let file? where Self.isStill(file): await Result { () async throws(RenderingError) in try await ImagePalette.extract(from: .file(file), count: swatchCount, using: renderer) }
                    case .some, nil: .success(nil)
                    }
                switch pictured {
                case .success(let palette?): return (nil, palette)
                case .failure(.cancelled): throw .cancelled
                case .success(nil), .failure: try WindowServerError.checkCancellation()
                }
                try WindowServerError.require(Self.isCurrent(configuration), .absent)
                try await capture.turns.requireAccess()
                try WindowServerError.checkCancellation()
                try WindowServerError.require(Self.isCurrent(configuration), .absent)
                let shot = try await capture.captureWallpaper(over: configuration?.bounds ?? Display.ID.main.bounds)
                let palette: ImagePalette? =
                    switch shot {
                    case let shot?: try await WindowServerError.catching { try await ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, using: renderer) }
                    case nil: nil
                    }
                return (shot?.windowID, palette)
            })
    }

    @MainActor private static func picture(on configuration: Display.Configuration?) -> URL? {
        let screen = isCurrent(configuration) ? configuration.map(\.id.screen) ?? NSScreen.screens.first : nil
        return screen.flatMap(NSWorkspace.shared.desktopImageURL(for:))
    }

    private static func isStill(_ file: URL) -> Bool { CGImageSourceCreateWithURL(file as CFURL, nil).map(CGImageSourceGetCount) == 1 }

    // --- [READING]

    @concurrent public func palette(on display: Display? = nil, maximumAge: Duration = .seconds(5)) async throws(WindowServerError) -> ImagePalette? {
        try await palette(on: display, maximumAge: maximumAge, at: elapsed())
    }

    private func palette(on display: Display?, maximumAge: Duration, at taken: Duration) async throws(WindowServerError) -> ImagePalette? {
        let configuration = display?.configuration
        let known = settled(on: configuration) { held in (request: Request(configuration: configuration, generation: held.generation), sample: held.samples[configuration?.id]) }
        switch known {
        case nil:
            try WindowServerError.checkCancellation()
            return nil
        case (_, let sample?)? where sample.configuration == configuration && taken - sample.taken < maximumAge: return sample.palette
        case (let request, _)?:
            let extracted = await readings.outcome(for: request) { [self] () async throws(WindowServerError) in try await extract(display, for: request, at: taken) }
            let isSettled = settled(on: configuration, in: request.generation) { _ in true } == true
            return try await isSettled ? (extracted ?? .failure(.cancelled)).get() : palette(on: display, maximumAge: maximumAge, at: taken)
        }
    }

    private static func isCurrent(_ configuration: Display.Configuration?) -> Bool { configuration.map { !$0.hasAttachment || $0.isCurrentAttachment } ?? true }

    private func extract(_ display: Display?, for request: Request, at taken: Duration) async throws(WindowServerError) -> ImagePalette? {
        let start = try state.withLock { held throws(WindowServerError) in try held.begin(request) }
        defer { update { $0.finish(request) } }
        let (windowID, palette) = try await read(display)
        let sample = palette.map { palette in Sample(configuration: request.configuration, taken: taken, windowID: windowID, palette: palette) }
        let isPublished = settled(on: request.configuration, in: request.generation) { $0.publish(sample, from: windowID, for: request.configuration?.id, startedAt: start) }
        return isPublished == true ? palette : nil
    }

    // --- [INVALIDATION]

    private func update<Value: Sendable>(_ change: (inout State) -> Value) -> Value {
        let (released, value) = state.withLock { held -> (ServerConnection?, Value) in (held.connection, change(&held)) }
        extendLifetime(released)
        return value
    }

    private func settled<Value: Sendable>(on configuration: Display.Configuration?, in generation: UInt64? = nil, _ use: (inout State) -> Value) -> Value? {
        let step = update { held -> Step<Value>? in
            let isExpected = (generation ?? held.generation) == held.generation
            return switch held.inspection {
            case _ where Task.isCancelled || !isExpected || !Self.isCurrent(configuration): nil
            case let inspection?: .inspect(inspection)
            case nil: .ready(use(&held))
            }
        }
        switch step {
        case nil: return nil
        case .ready(let value)?: return value
        case .inspect(let inspection)?:
            let changed = inspection.findsWallpaper()
            update { $0.conclude(inspection, changed: changed) }
            return settled(on: configuration, in: generation, use)
        }
    }

    public func invalidate() { update { $0 = $0.invalidated } }

    public func invalidate(for change: WindowServerEvent, on connection: ServerConnection) {
        switch change {
        case .activeSpaceChanged: invalidate()
        case .window(let id, let change): update { $0.notice(id, change: change, on: connection) }
        case .application, .frontmostApplicationChanged, .missionControlChanged, .secureInputChanged: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImagePalette.Swatch {
    @MainActor public static var systemAccent: Self? {
        let components = CGColorSpace(name: CGColorSpace.extendedLinearSRGB).flatMap { space in
            NSColor.controlAccentColor.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components
        }
        return components.flatMap { rgb in rgb.count >= 3 ? Self(linearRGB: SIMD3(Float(rgb[0]), Float(rgb[1]), Float(rgb[2])), weight: 1) : nil }
    }
}

extension CaptureService {
    @concurrent public func captureWallpaper(over area: CGRect? = nil) async throws(WindowServerError) -> CapturedWindowFrame? {
        try WindowServerError.checkCancellation()
        let windows = try connection.windows(reading: [])
        let ranked = windows.lazy.filter(\.isWallpaper).compactMap { window -> (record: WindowRecord, rank: (Int, Int, CGFloat))? in
            let shared = area.map(window.bounds.intersection) ?? window.bounds
            return shared.isFiniteNonEmpty ? (window, (window.isOrderedIn ? 1 : 0, window.tags.contains(.desktopPicture) ? 1 : 0, shared.width * shared.height)) : nil
        }
        return switch ranked.max(by: { lhs, rhs in lhs.rank < rhs.rank })?.record {
        case let window?:
            try await captureWindow(
                window.id, region: area.map(window.bounds.intersection), options: CaptureOptions(scale: 1), catalog: Catalog(windows: windows, transport: connection.transport),
                ownerPID: window.ownerPID)
        case nil: nil
        }
    }
}

extension WindowRecord {
    fileprivate var isWallpaper: Bool {
        let desktopLevel = CGWindowLevelForKey(.desktopWindow)
        return tags.contains(.desktopPicture) || level == desktopLevel || level == desktopLevel + 1
    }
}
