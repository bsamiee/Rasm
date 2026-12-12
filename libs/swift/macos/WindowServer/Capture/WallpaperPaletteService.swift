package import Encoding
internal import AppKit
package import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Foundation
package import Rendering
internal import Synchronization
package import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

package enum AccentMode: Equatable, Sendable {
    case system
    case wallpaper
    case custom(primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?)
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let fallbackAccent = ImagePalette.Swatch(linearRGB: SIMD3(0, 0.195, 1), weight: 1)

// --- [MODELS] --------------------------------------------------------------------------

package enum AccentPalette: Equatable, Sendable {
    case system(ImagePalette.Swatch)
    case wallpaper(windowID: CGWindowID, palette: ImagePalette)
    case custom(primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?)

    package var accents: (primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?) {
        switch self {
        case .system(let primary): (primary, nil)
        case .wallpaper(_, let palette): (palette.accent, palette.secondaryAccent)
        case .custom(let primary, let secondary): (primary, secondary)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class WallpaperPaletteService<ClockType: Clock<Duration>>: Sendable {
    // --- [STATE]

    private enum Sample: Sendable {
        case reading(id: UUID, task: Task<Result<AccentPalette, DomainError<WindowServerReason>>, Never>)
        case ready(taken: ClockType.Instant, palette: AccentPalette)
    }

    private let captureWallpaper: @Sendable (CGRect?) async throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)?
    private let systemAccent: @MainActor @Sendable () -> ImagePalette.Swatch
    private let imagingQueue: ImagingQueue?
    private let clock: ClockType
    private let swatchCount: Int
    private let samples = Mutex([DisplayFrame.ID?: (bounds: CGRect?, sample: Sample)]())

    // --- [INITIALIZATION]

    init(
        captureWallpaper: @escaping @Sendable (CGRect?) async throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)?,
        systemAccent: @escaping @MainActor @Sendable () -> ImagePalette.Swatch, imagingQueue: ImagingQueue?, clock: ClockType, swatchCount: Int
    ) { (self.captureWallpaper, self.systemAccent, self.imagingQueue, self.clock, self.swatchCount) = (captureWallpaper, systemAccent, imagingQueue, clock, max(2, swatchCount)) }

    package convenience init(captureService: CaptureService, imagingQueue: ImagingQueue? = nil, clock: ClockType = ContinuousClock(), swatchCount: Int = 5) {
        self.init(
            captureWallpaper: { area throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)? in
                let overlap = { (window: WindowRecord) -> CGFloat in
                    let shared = area.map(window.bounds.intersection) ?? window.bounds
                    return shared.isFiniteNonEmpty ? shared.width * shared.height : 0
                }
                let windows = captureService.connection.windows(reading: .title)
                let wallpaper = windows.compactMap { window -> (record: WindowRecord, rank: Int, area: CGFloat)? in
                    let covered = overlap(window)
                    return covered > 0 ? window.wallpaperRank.map { (window, $0, covered) } : nil
                }.max { lhs, rhs in (lhs.rank, lhs.record.isOrderedIn ? 1 : 0, lhs.area) < (rhs.rank, rhs.record.isOrderedIn ? 1 : 0, rhs.area) }
                return switch wallpaper {
                case let selection?:
                    try await (
                        selection.record.id,
                        captureService.captureWindow(
                            selection.record.id, scale: 1, region: area.map(selection.record.bounds.intersection), catalog: CaptureService.Catalog(windows: windows, screen: nil),
                            ownerPID: selection.record.ownerPID
                        ).image
                    )
                case nil: nil
                }
            },
            systemAccent: {
                let rgb = CGColorSpace(name: CGColorSpace.extendedLinearSRGB).flatMap { space in
                    NSColor.controlAccentColor.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components
                }
                return rgb.flatMap { rgb in rgb.count >= 3 ? ImagePalette.Swatch(linearRGB: SIMD3(Float(rgb[0]), Float(rgb[1]), Float(rgb[2])), weight: 1) : nil } ?? fallbackAccent
            }, imagingQueue: imagingQueue, clock: clock, swatchCount: swatchCount)
    }

    // --- [RESOLUTION]

    package func invalidateCache() {
        let reading = samples.withLock { held in
            let tasks = held.values.compactMap { entry in
                switch entry.sample {
                case .reading(_, let task): task
                case .ready: nil
                }
            }
            held.removeAll()
            return tasks
        }
        reading.forEach { $0.cancel() }
    }

    package func invalidateCache(for change: WindowServerEvent, on connection: ServerConnection) {
        let changed =
            switch change {
            case .activeSpaceChanged: true
            case .windowCreated(let id), .windowShown(let id), .windowTitleChanged(let id), .windowAddedToSpace(_, let id):
                !samples.withLock(\.isEmpty) && connection.window(id: id, reading: .title)?.wallpaperRank != nil
            case .windowDestroyed(let id), .windowHidden(let id), .windowRemovedFromSpace(_, let id):
                samples.withLock { held in
                    held.values.contains { entry in
                        switch entry.sample {
                        case .ready(_, .wallpaper(let windowID, _)): windowID == id
                        default: false
                        }
                    }
                }
            default: false
            }
        (changed ? invalidateCache : nil)?()
    }

    @concurrent package func palette(for mode: AccentMode, on display: DisplayFrame? = nil, maximumAge: Duration = .seconds(5)) async throws(DomainError<WindowServerReason>) -> AccentPalette {
        switch mode {
        case .system: await .system(systemAccent())
        case .custom(let primary, let secondary): .custom(primary: primary, secondary: secondary)
        case .wallpaper: try await wallpaperPalette(on: display, maximumAge: maximumAge)
        }
    }

    private func wallpaperPalette(on display: DisplayFrame?, maximumAge: Duration) async throws(DomainError<WindowServerReason>) -> AccentPalette {
        let now = clock.now
        let selected = samples.withLock { held in
            let prior = held[display?.id].flatMap { entry in entry.bounds == display?.bounds ? entry.sample : nil }
            let chosen: Sample =
                switch prior {
                case let .ready(taken, palette) where taken.duration(to: now) < maximumAge: .ready(taken: taken, palette: palette)
                case let .reading(id, task) where maximumAge > .zero: .reading(id: id, task: task)
                case .ready, .reading, nil:
                    .reading(id: UUID(), task: Task { [self] in await Result { () async throws(DomainError<WindowServerReason>) -> AccentPalette in try await sample(display) } })
                }
            held[display?.id] = (display?.bounds, chosen)
            return chosen
        }
        return switch selected {
        case .ready(_, let palette): palette
        case .reading(let id, let task): try await store(task.value, id: id, for: display)
        }
    }

    private func store(_ result: Result<AccentPalette, DomainError<WindowServerReason>>, id: UUID, for display: DisplayFrame?) throws(DomainError<WindowServerReason>) -> AccentPalette {
        let now = clock.now
        samples.withLock { held in
            switch held[display?.id]?.sample {
            case .reading(let current, _) where current == id:
                switch result {
                case .success(.wallpaper(let windowID, let palette)): held[display?.id] = (display?.bounds, .ready(taken: now, palette: .wallpaper(windowID: windowID, palette: palette)))
                case .success(.system), .success(.custom), .failure: held[display?.id] = nil
                }
            case .reading, .ready, nil: break
            }
        }
        try DomainError<WindowServerReason>.catching(subject: "wallpaper palette") { try Task.checkCancellation() }
        return try result.get()
    }

    private func sample(_ display: DisplayFrame?) async throws(DomainError<WindowServerReason>) -> AccentPalette {
        let shot = try await captureWallpaper(display?.bounds)
        let extracted: AccentPalette? = try shot.flatMap { shot throws(DomainError<WindowServerReason>) -> AccentPalette? in
            try DomainError<WindowServerReason>.catching(subject: "wallpaper palette \(shot.windowID)", as: WindowServerReason.imaging) { () throws(DomainError<ImagingReason>) -> ImagePalette? in
                try ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, context: imagingQueue?.ciContext)
            }.map { palette in .wallpaper(windowID: shot.windowID, palette: palette) }
        }
        return switch extracted {
        case let palette?: palette
        case nil: await .system(systemAccent())
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
