internal import AppKit
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Desktop
internal import Encoding
internal import Foundation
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
        let connection: ServerConnection?

        func findsWallpaper() -> Bool {
            do throws(WindowServerError) {
                let rows = try WindowServerError.require(connection, or: .notOpen).windows(.ids(windows), reading: [])
                return rows.count != windows.count || rows.contains(where: \.isWallpaper)
            } catch { return true }
        }
    }

    private enum Step<Value: Sendable>: Sendable {
        case ready(Value)
        case inspect(Inspection)
        case wait(Deferred<Void, Never>)
    }

    private struct State: Sendable {
        var generation: UInt64 = 0
        var samples: [Display.ID?: Sample] = [:]
        var active = 0
        var changes: [CGWindowID: UInt64] = [:]
        var latest: UInt64 = 0
        var inspected: UInt64 = 0
        weak var connection: ServerConnection?
        var reservation: Deferred<Void, Never>?

        var invalidated: Self { State(generation: generation &+ 1) }

        var inspection: Inspection? {
            let windows = changes.compactMap { id, change in change > inspected ? id : nil }
            return windows.isEmpty ? nil : Inspection(windows: windows, latest: latest, generation: generation, connection: connection)
        }

        private var pruned: Self {
            var next = self
            next.changes = active > 0 ? changes : changes.filter { _, change in !samples.isEmpty && change > inspected }
            next.connection = next.changes.isEmpty ? nil : connection
            return next
        }

        mutating func notice(_ id: CGWindowID, change: WindowServerEvent.Change, on source: ServerConnection) {
            let isTracked =
                switch change {
                case .created, .shown, .titleChanged, .addedToSpace: active > 0 || !samples.isEmpty
                case .moved, .resized, .reordered, .hidden, .removedFromSpace, .destroyed: active > 0
                }
            let capacity = source.windowAccess.processes?.policy.windowCacheCapacity ?? 0
            let fits = (changes.isEmpty || connection === source) && capacity > 0 && (changes[id] != nil || changes.count < capacity)
            let isSource = samples.values.contains { sample in sample.windowID == id }
            latest &+= 1
            changes[id] = isTracked ? latest : changes[id]
            connection = isTracked ? source : connection
            self = isSource || (isTracked && !fits) ? invalidated : self
        }

        mutating func conclude(_ inspection: Inspection, changed: Bool) {
            switch inspection.generation {
            case generation:
                reservation = nil
                inspected = inspection.latest
                self = changed ? invalidated : pruned
            default: break
            }
        }

        mutating func begin(_ request: Request) throws(WindowServerError) -> UInt64 {
            try WindowServerError.require(generation == request.generation && WallpaperPaletteService.isCurrent(request.configuration) && !Task.isCancelled, .cancelled)
            active += 1
            return latest
        }

        mutating func publish(_ palette: ImagePalette?, from windowID: CGWindowID?, for configuration: Display.Configuration?, at taken: Duration, startedAt start: UInt64) -> Bool {
            let id = configuration?.id
            let isOutdated = (windowID.flatMap { window in changes[window] } ?? 0) > start
            let isNewest = !isOutdated && (samples[id]?.taken ?? taken) <= taken
            samples[id] = isNewest ? palette.map { Sample(configuration: configuration, taken: taken, windowID: windowID, palette: $0) } : samples[id]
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

    public convenience init(capture: CaptureService, swatchCount: Int = 5, options: CaptureOptions = CaptureOptions(scale: 1)) {
        self.init(read: { display throws(WindowServerError) in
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
            let shot = try await capture.captureWallpaper(over: configuration?.bounds ?? Display.ID.main.bounds, options: options)
            let palette: ImagePalette? =
                switch shot {
                case let shot?: try await WindowServerError.catching { try await ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, using: renderer) }
                case nil: nil
                }
            return (shot?.windowID, palette)
        })
    }

    package init(clock: some Clock<Duration> = ContinuousClock(), read: @escaping @Sendable (Display?) async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?)) {
        let start = clock.now
        (elapsed, self.read) = ({ start.duration(to: clock.now) }, read)
    }

    private static func isCurrent(_ configuration: Display.Configuration?) -> Bool { configuration.map { !$0.hasAttachment || $0.isCurrentAttachment } ?? true }

    // --- [READING]

    @concurrent public func palette(on display: Display? = nil, maximumAge: Duration = .seconds(5)) async throws(WindowServerError) -> ImagePalette? {
        let configuration = display?.configuration
        while let (request, sample) = await settled(on: configuration, { held in (Request(configuration: configuration, generation: held.generation), held.samples[configuration?.id]) }) {
            let taken = elapsed()
            switch sample {
            case let sample? where sample.configuration == configuration && taken - sample.taken < maximumAge: return sample.palette
            default: break
            }
            let extracted = await readings.outcome(for: request) { [self] () async throws(WindowServerError) in try await extract(display, for: request, at: taken) }
            let current = await settled(on: configuration) { $0.generation }
            try WindowServerError.checkCancellation()
            switch (current, extracted) {
            case (nil, _): return nil
            case (let generation?, _) where generation == request.generation: return try (extracted ?? .failure(.cancelled)).get()
            case (_, .failure(let failure)?) where failure != .cancelled: throw failure
            default: continue
            }
        }
        try WindowServerError.checkCancellation()
        return nil
    }

    private func extract(_ display: Display?, for request: Request, at taken: Duration) async throws(WindowServerError) -> ImagePalette? {
        let start = try state.withLock { held throws(WindowServerError) in try held.begin(request) }
        defer { update { $0.finish(request) } }
        let (windowID, palette) = try await read(display)
        let isPublished = await settled(on: request.configuration, in: request.generation) { held in held.publish(palette, from: windowID, for: request.configuration, at: taken, startedAt: start) }
        return isPublished == true ? palette : nil
    }

    @MainActor private static func picture(on configuration: Display.Configuration?) -> URL? {
        let screen = isCurrent(configuration) ? configuration.map(\.id.screen) ?? NSScreen.screens.first : nil
        return screen.flatMap(NSWorkspace.shared.desktopImageURL(for:))
    }

    private static func isStill(_ file: URL) -> Bool { CGImageSourceCreateWithURL(file as CFURL, nil).map(CGImageSourceGetCount) == 1 }

    // --- [INVALIDATION]

    public func invalidate() { update { $0 = $0.invalidated } }

    public func invalidate(for change: WindowServerEvent, on connection: ServerConnection) {
        switch change {
        case .activeSpaceChanged: invalidate()
        case .window(let id, let change): update { $0.notice(id, change: change, on: connection) }
        case .application, .frontmostApplicationChanged, .missionControlChanged, .secureInputChanged: break
        }
    }

    private func update(_ change: (inout State) -> Void) {
        state.withLock { held in
            let reservation = held.reservation
            change(&held)
            return reservation === held.reservation ? nil : reservation
        }?.resolve()
    }

    private func settled<Value: Sendable>(on configuration: Display.Configuration?, in generation: UInt64? = nil, _ use: (inout State) -> Value) async -> Value? {
        func next(_ held: inout State) -> Step<Value>? {
            switch held.reservation {
            case _ where Task.isCancelled || (generation ?? held.generation) != held.generation || !Self.isCurrent(configuration): nil
            case let reservation?: .wait(reservation)
            case nil:
                held.inspection.map { inspection in
                    held.reservation = Deferred()
                    return .inspect(inspection)
                } ?? .ready(use(&held))
            }
        }
        while let step = state.withLock({ held in next(&held) }) {
            switch step {
            case .ready(let value): return value
            case .wait(let reservation): _ = await reservation.outcome()
            case .inspect(let inspection):
                let changed = inspection.findsWallpaper()
                update { $0.conclude(inspection, changed: changed) }
            }
        }
        return nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImagePalette.Swatch {
    @MainActor public static var systemAccent: Self? {
        var components: [CGFloat]?
        NSApplication.shared.effectiveAppearance.performAsCurrentDrawingAppearance {
            components = CGColorSpace(name: CGColorSpace.extendedLinearSRGB).flatMap { space in
                NSColor.controlAccentColor.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components
            }
        }
        return components.flatMap { rgb in rgb.count >= 3 ? Self(linearRGB: SIMD3(Float(rgb[0]), Float(rgb[1]), Float(rgb[2])), weight: 1) : nil }
    }
}

extension CaptureService {
    @concurrent public func captureWallpaper(over area: CGRect? = nil, options: CaptureOptions = CaptureOptions(scale: 1)) async throws(WindowServerError) -> CapturedWindowFrame? {
        try WindowServerError.checkCancellation()
        let windows = try connection.windows(reading: [])
        let ranked = windows.lazy.filter(\.isWallpaper).compactMap { window -> (record: WindowRecord, rank: (Int, Int, CGFloat))? in
            let shared = area.map(window.bounds.intersection) ?? window.bounds
            return shared.isFiniteNonEmpty ? (window, (window.isOrderedIn ? 1 : 0, window.tags.contains(.desktopPicture) ? 1 : 0, shared.width * shared.height)) : nil
        }
        return switch ranked.max(by: { lhs, rhs in lhs.rank < rhs.rank })?.record {
        case let window?:
            try await captureWindow(
                window.id, region: area.map(window.bounds.intersection), options: options, catalog: Catalog(windows: windows, transport: connection.transport), ownerPID: window.ownerPID)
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
