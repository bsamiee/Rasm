internal import AppKit
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Desktop
internal import Encoding
internal import Foundation
internal import ImageIO
internal import MemberwiseInit
internal import Privacy
public import Rendering
internal import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) public final class WallpaperPaletteService: Sendable {
    private struct Request: Hashable {
        let display: Display.ID?
        let bounds: CGRect?
        let generation: UInt64
    }

    private struct Sample {
        let bounds: CGRect?
        let taken: ContinuousClock.Instant
        let windowID: CGWindowID?
        let palette: ImagePalette
    }

    private struct State {
        var generation: UInt64 = 0
        var isRequested = false
        var samples: [Display.ID?: Sample] = [:]
    }

    @Init(.package, escaping: true) private let currentInstant: @Sendable () -> ContinuousClock.Instant
    @Init(.package, escaping: true) private let read: @Sendable (Display?) async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?)
    private let readings = SharedTasks<Request, ImagePalette?, WindowServerError>()
    private let state = Mutex(State())

    public convenience init(capture: CaptureService, swatchCount: Int = 5) {
        self.init(
            currentInstant: { .now },
            read: { display throws(WindowServerError) in
                let pictured: ImagePalette? =
                    switch await Self.picture(on: display) {
                    case let file? where Self.isStill(file):
                        switch await Result(catching: { () async throws(RenderingError) in try await ImagePalette.extract(from: .file(file), count: swatchCount, queue: capture.imagingQueue) }) {
                        case .success(let palette): palette
                        case .failure: nil
                        }
                    case .some, nil: nil
                    }
                switch (pictured, Permission.screenCapture.missing) {
                case (let palette?, _): return (nil, palette)
                case (nil, let missing?): throw WindowServerError.privacy(missing)
                case (nil, nil):
                    let shot = try await capture.captureWallpaper(over: display?.bounds ?? Display.ID.main.bounds)
                    let palette: ImagePalette? =
                        switch shot {
                        case let shot?:
                            try await WindowServerError.catching { try await ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, context: capture.imagingQueue?.ciContext) }
                        case nil: nil
                        }
                    return (shot?.windowID, palette)
                }
            })
    }

    @MainActor private static func picture(on display: Display?) -> URL? {
        let screen = display.map(\.id.screen) ?? NSScreen.screens.first
        return screen.flatMap(NSWorkspace.shared.desktopImageURL(for:))
    }

    private static func isStill(_ file: URL) -> Bool { CGImageSourceCreateWithURL(file as CFURL, nil).map(CGImageSourceGetCount) == 1 }

    @concurrent public func palette(on display: Display? = nil, maximumAge: Duration = .seconds(5)) async throws(WindowServerError) -> ImagePalette? {
        let now = currentInstant()
        let (generation, sample) = state.withLock { held in
            held.isRequested = true
            return (held.generation, held.samples[display?.id])
        }
        return switch sample {
        case let sample? where sample.bounds == display?.bounds && sample.taken.duration(to: now) < maximumAge: sample.palette
        default:
            try await readings.value(for: Request(display: display?.id, bounds: display?.bounds, generation: generation)) { [self] () async throws(WindowServerError) in
                let (windowID, palette) = try await read(display)
                state.withLock { held in
                    switch (palette, held.generation == generation) {
                    case (let palette?, true): held.samples[display?.id] = Sample(bounds: display?.bounds, taken: now, windowID: windowID, palette: palette)
                    default: ()
                    }
                }
                return palette
            }
        }
    }

    public func invalidate() { state.withLock { held in held = State(generation: held.generation + 1) } }

    public func invalidate(for change: WindowServerEvent, on connection: ServerConnection) {
        let isOutdated =
            switch change {
            case .activeSpaceChanged: true
            case .window(let id, .created), .window(let id, .shown), .window(let id, .titleChanged), .window(let id, .addedToSpace):
                state.withLock(\.isRequested) && (try? connection.window(id: id, reading: .title))?.wallpaperRank != nil
            case .window(let id, .destroyed), .window(let id, .hidden), .window(let id, .removedFromSpace): state.withLock { held in held.samples.values.contains { sample in sample.windowID == id } }
            case .window(_, .moved), .window(_, .resized), .window(_, .reordered), .application, .frontmostApplicationChanged, .missionControlChanged, .secureInputChanged: false
            }
        switch isOutdated {
        case true: invalidate()
        case false: ()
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
        let windows = try connection.windows(reading: .title)
        let ranked = windows.compactMap { window -> (record: WindowRecord, rank: Int, area: CGFloat)? in
            let shared = area.map(window.bounds.intersection) ?? window.bounds
            return shared.isFiniteNonEmpty ? window.wallpaperRank.map { rank in (window, rank, shared.width * shared.height) } : nil
        }
        let wallpaper = ranked.max { lhs, rhs in (lhs.rank, lhs.record.isOrderedIn ? 1 : 0, lhs.area) < (rhs.rank, rhs.record.isOrderedIn ? 1 : 0, rhs.area) }?.record
        return switch wallpaper {
        case let window?:
            try await captureWindow(
                window.id, region: area.map(window.bounds.intersection), options: CaptureOptions(scale: 1), catalog: Catalog(windows: windows, screen: nil), ownerPID: window.ownerPID)
        case nil: nil
        }
    }
}

extension WindowRecord {
    fileprivate var wallpaperRank: Int? {
        let desktopLevel = CGWindowLevelForKey(.desktopWindow)
        return switch self {
        case _ where tags.contains(.desktopPicture): 2
        case _ where title?.hasPrefix("Wallpaper") == true || title == "Desktop Picture": 1
        case _ where level == desktopLevel || level == desktopLevel + 1: 0
        default: nil
        }
    }
}
