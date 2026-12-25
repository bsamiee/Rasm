internal import AppKit
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Desktop
internal import Encoding
internal import Foundation
internal import ImageIO
internal import Privacy
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class WallpaperPaletteService: Sendable {
    private struct Sample {
        let id = UUID()
        let bounds: CGRect?
        let taken: ContinuousClock.Instant
        let task: Task<Result<(windowID: CGWindowID?, palette: ImagePalette?), WindowServerError>, Never>
        var windowID: CGWindowID?
    }

    private let read: @Sendable (Display?) async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?)
    private let currentInstant: @Sendable () -> ContinuousClock.Instant
    private let samples = Mutex<[Display.ID?: Sample]>([:])

    package init(
        currentInstant: @escaping @Sendable () -> ContinuousClock.Instant, read: @escaping @Sendable (Display?) async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?)
    ) { (self.currentInstant, self.read) = (currentInstant, read) }

    public convenience init(capture: CaptureService, swatchCount: Int = 5) {
        self.init(
            currentInstant: { .now },
            read: { display throws(WindowServerError) in
                let pictured: ImagePalette? =
                    switch await Self.stillPicture(on: display) {
                    case let file?:
                        switch await Result(catching: { () async throws(RenderingError) in try await ImagePalette.extract(from: .file(file), count: swatchCount, queue: capture.imagingQueue) }) {
                        case .success(let palette): palette
                        case .failure: nil
                        }
                    case nil: nil
                    }
                switch (pictured, Permission.screenCapture.missing) {
                case (let palette?, _): return (nil, palette)
                case (nil, let missing?): throw WindowServerError(.privacy(missing))
                case (nil, nil):
                    let shot = try await capture.captureWallpaper(over: display?.bounds)
                    let palette = try shot.flatMap { shot throws(WindowServerError) in
                        try WindowServerError.catching(as: WindowServerError.Reason.rendering) { () throws(RenderingError) in
                            try ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, context: capture.imagingQueue?.ciContext)
                        }
                    }
                    return (shot?.windowID, palette)
                }
            })
    }

    @MainActor private static func stillPicture(on display: Display?) -> URL? {
        let screen = display.map { display in NSScreen.screens.first { screen in screen.cgDirectDisplayID == display.id.rawValue } } ?? NSScreen.screens.first
        return screen.flatMap(NSWorkspace.shared.desktopImageURL(for:)).flatMap { file in
            CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { source in CGImageSourceGetCount(source) == 1 ? file : nil }
        }
    }

    @concurrent public func palette(on display: Display? = nil, maximumAge: Duration = .seconds(5)) async throws(WindowServerError) -> ImagePalette? {
        let now = currentInstant()
        let sample = samples.withLock { held in
            let recent = held[display?.id].flatMap { prior in prior.bounds == display?.bounds && prior.taken.duration(to: now) < maximumAge ? prior : nil }
            let chosen =
                recent
                ?? Sample(
                    bounds: display?.bounds, taken: now,
                    task: Task { [read] in await Result { () async throws(WindowServerError) -> (windowID: CGWindowID?, palette: ImagePalette?) in try await read(display) } })
            held[display?.id] = chosen
            return chosen
        }
        let result = await sample.task.value
        samples.withLock { held in
            switch (held[display?.id]?.id == sample.id, result) {
            case (true, .success(let reading)) where reading.palette != nil: held[display?.id]?.windowID = reading.windowID
            case (true, _): held[display?.id] = nil
            case (false, _): ()
            }
        }
        try WindowServerError.catching { try Task.checkCancellation() }
        return try result.get().palette
    }

    public func invalidate() { samples.withLock { held in exchange(&held, with: [:]) }.values.forEach { sample in sample.task.cancel() } }

    public func invalidate(for change: WindowServerEvent, on connection: ServerConnection) {
        let changed =
            switch change {
            case .activeSpaceChanged: true
            case .windowCreated(let id), .windowShown(let id), .windowTitleChanged(let id), .windowAddedToSpace(_, let id):
                !samples.withLock(\.isEmpty) && connection.window(id: id, reading: .title)?.wallpaperRank != nil
            case .windowDestroyed(let id), .windowHidden(let id), .windowRemovedFromSpace(_, let id): samples.withLock { held in held.values.contains { sample in sample.windowID == id } }
            default: false
            }
        (changed ? invalidate : nil)?()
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
        let windows = connection.windows(reading: .title)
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
