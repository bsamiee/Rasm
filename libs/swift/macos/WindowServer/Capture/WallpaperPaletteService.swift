public import Errors
internal import AppKit
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Imaging
internal import Synchronization
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum AccentMode: Equatable, Sendable {
    case system
    case wallpaper
    case custom(primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?)
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let fallbackAccent = ImagePalette.Swatch(linearRGB: SIMD3(0, 0.195, 1), weight: 1)

// --- [MODELS] --------------------------------------------------------------------------

public enum AccentPalette: Equatable, Sendable {
    case system(ImagePalette.Swatch)
    case wallpaper(windowID: CGWindowID, palette: ImagePalette)
    case custom(primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?)

    public var accents: (primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?) {
        switch self {
        case .system(let primary): (primary, nil)
        case .wallpaper(_, let palette): (palette.accent, palette.secondaryAccent)
        case .custom(let primary, let secondary): (primary, secondary)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class WallpaperPaletteService<ClockType: Clock<Duration>>: Sendable {
    // --- [STATE]

    private let captureWallpaper: @Sendable (CGRect?) async throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)?
    private let systemAccent: @MainActor @Sendable () -> ImagePalette.Swatch
    private let imagingQueue: ImagingQueue?
    private let clock: ClockType
    private let swatchCount: Int
    private let samples = Mutex([DisplayFrame.ID?: (bounds: CGRect?, taken: ClockType.Instant, palette: AccentPalette)]())

    // --- [INITIALIZATION]

    init(
        captureWallpaper: @escaping @Sendable (CGRect?) async throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)?,
        systemAccent: @escaping @MainActor @Sendable () -> ImagePalette.Swatch, imagingQueue: ImagingQueue?, clock: ClockType, swatchCount: Int
    ) { (self.captureWallpaper, self.systemAccent, self.imagingQueue, self.clock, self.swatchCount) = (captureWallpaper, systemAccent, imagingQueue, clock, max(2, swatchCount)) }

    package convenience init(captureService: CaptureService, imagingQueue: ImagingQueue? = nil, clock: ClockType = ContinuousClock(), swatchCount: Int = 5) {
        self.init(
            captureWallpaper: { area throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)? in
                let overlap = { (window: WindowRecord) -> CGFloat in
                    let shared = window.bounds.intersection(area ?? .infinite)
                    return shared.width * shared.height
                }
                let wallpaper = captureService.connection.windows(reading: []).filter { window in window.tags.contains(.desktopPicture) && overlap(window) > 0 }.max { lhs, rhs in
                    overlap(lhs) < overlap(rhs)
                }
                return switch wallpaper {
                case let window?: try await (window.id, captureService.captureWindow(window.id, scale: 1, region: area.map(window.bounds.intersection)).image)
                case nil: nil
                }
            },
            systemAccent: {
                let rgb = CGColorSpace(name: CGColorSpace.extendedLinearSRGB).flatMap { space in
                    NSColor.controlAccentColor.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components
                }
                return rgb.map { rgb in ImagePalette.Swatch(linearRGB: SIMD3(rgb.prefix(3).map { Float($0) }), weight: 1) } ?? fallbackAccent
            }, imagingQueue: imagingQueue, clock: clock, swatchCount: swatchCount)
    }

    // --- [RESOLUTION]

    @concurrent public func palette(for mode: AccentMode, on display: DisplayFrame? = nil, maximumAge: Duration = .seconds(5)) async throws(DomainError<WindowServerReason>) -> AccentPalette {
        let now = clock.now
        let fresh = samples.withLock { held in held[display?.id] }.flatMap { sample in sample.bounds == display?.bounds && sample.taken.duration(to: now) < maximumAge ? sample.palette : nil }
        return switch (mode, fresh) {
        case (.system, _): await .system(systemAccent())
        case (.custom(let primary, let secondary), _): .custom(primary: primary, secondary: secondary)
        case (.wallpaper, let palette?): palette
        case (.wallpaper, nil): try await sample(display)
        }
    }

    private func sample(_ display: DisplayFrame?) async throws(DomainError<WindowServerReason>) -> AccentPalette {
        let shot = try await captureWallpaper(display?.bounds)
        let extracted: AccentPalette? = try shot.flatMap { shot throws(DomainError<WindowServerReason>) -> AccentPalette? in
            try DomainError<WindowServerReason>.catching(subject: "wallpaper palette \(shot.windowID)", as: WindowServerReason.imaging) { () throws(DomainError<ImagingReason>) -> ImagePalette? in
                try ImagePalette.extract(from: CIImage(cgImage: shot.image), count: swatchCount, context: imagingQueue?.ciContext)
            }.map { palette in .wallpaper(windowID: shot.windowID, palette: palette) }
        }
        extracted.map { palette in samples.withLock { held in held[display?.id] = (display?.bounds, clock.now, palette) } }
        return switch extracted {
        case let palette?: palette
        case nil: await .system(systemAccent())
        }
    }
}
