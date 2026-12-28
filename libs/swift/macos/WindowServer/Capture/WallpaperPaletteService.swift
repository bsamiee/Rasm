internal import AppKit
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Desktop
internal import Encoding
internal import Foundation
internal import ImageIO
public import Imaging
internal import MemberwiseInit
internal import Rendering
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
                let renderer = try capture.imagingQueue.map { queue throws(WindowServerError) in try WindowServerError.catching { try Renderer.shared(for: queue.device) } }
                let pictured: Result<ImagePalette?, RenderingError> =
                    switch await Self.picture(on: display) {
                    case let file? where Self.isStill(file):
                        await Result { () async throws(RenderingError) in try await ImagePalette.extract(from: .file(file), count: swatchCount, using: renderer) }
                    case .some, nil: .success(nil)
                    }
                switch pictured {
                case .success(let palette?): return (nil, palette)
                case .failure(.cancelled): throw .cancelled
                case .success(nil), .failure: try WindowServerError.checkCancellation()
                }
                try await capture.turns.requireAccess()
                let shot = try await capture.captureWallpaper(over: display?.bounds ?? Display.ID.main.bounds)
                let palette: ImagePalette? =
                    switch shot {
                    case let shot?:
                        try await WindowServerError.catching { try await ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, using: renderer) }
                    case nil: nil
                    }
                return (shot?.windowID, palette)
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
                state.withLock(\.isRequested) && (try? connection.window(id: id, reading: []))?.isWallpaper == true
            case .window(let id, .destroyed), .window(let id, .hidden), .window(let id, .removedFromSpace), .window(let id, .moved), .window(let id, .resized), .window(let id, .reordered):
                state.withLock { held in held.samples.values.contains { sample in sample.windowID == id } }
            case .application, .frontmostApplicationChanged, .missionControlChanged, .secureInputChanged: false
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
        let windows = try connection.windows(reading: [])
        let ranked = windows.lazy.filter(\.isWallpaper).compactMap { window -> (record: WindowRecord, rank: (Int, Int, CGFloat))? in
            let shared = area.map(window.bounds.intersection) ?? window.bounds
            return shared.isFiniteNonEmpty ? (window, (window.isOrderedIn ? 1 : 0, window.tags.contains(.desktopPicture) ? 1 : 0, shared.width * shared.height)) : nil
        }
        return switch ranked.max(by: { lhs, rhs in lhs.rank < rhs.rank })?.record {
        case let window?:
            try await captureWindow(window.id, region: area.map(window.bounds.intersection), options: CaptureOptions(scale: 1), catalog: Catalog(windows: windows), ownerPID: window.ownerPID)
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
