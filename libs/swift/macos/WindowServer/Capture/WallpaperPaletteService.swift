public import Errors
internal import AppKit
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Foundation
public import Imaging
internal import Synchronization
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum AccentMode: Equatable, Sendable {
    case system
    case wallpaper
    case custom(primary: ImagePalette.Swatch, secondary: ImagePalette.Swatch?)
}

public enum AccentPaletteSource: Equatable, Hashable, Sendable {
    case system
    case wallpaper(windowID: CGWindowID)
    case custom
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WallpaperPalettePolicy: Equatable, Sendable {
    public let throttleInterval: Duration
    public let swatchCount: Int

    public static let `default` = Self()

    public init(throttleInterval: Duration = .seconds(5), swatchCount: Int = 5) {
        self.throttleInterval = throttleInterval
        self.swatchCount = max(2, swatchCount)
    }
}

public struct ResolvedAccentPalette: Equatable, Sendable {
    public let source: AccentPaletteSource
    public let primary: ImagePalette.Swatch
    public let secondary: ImagePalette.Swatch?
    public let palette: ImagePalette?

    public init(
        source: AccentPaletteSource,
        primary: ImagePalette.Swatch,
        secondary: ImagePalette.Swatch?,
        palette: ImagePalette?,
    ) {
        self.source = source
        self.primary = primary
        self.secondary = secondary
        self.palette = palette
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let fallbackAccentSwatch = ImagePalette.Swatch(linearRGB: SIMD3(0, 0.478, 1), weight: 1)

// --- [SERVICES] ------------------------------------------------------------------------

public final class WallpaperPaletteService<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
    // --- [STATE]

    private let captureWallpaperImage: @Sendable (CGRect?) async throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)?
    private let systemAccentSwatch: @MainActor @Sendable () -> ImagePalette.Swatch
    private let imagingQueue: ImagingQueue?
    private let clock: ClockType
    private let policy: WallpaperPalettePolicy
    private let cache = Mutex([UInt32?: (bounds: CGRect?, sampleTime: ClockType.Instant, palette: ResolvedAccentPalette)]())

    // --- [INITIALIZATION]

    public convenience init(
        captureService: CaptureService,
        catalog: WindowCatalog,
        imagingQueue: ImagingQueue? = nil,
        clock: ClockType = ContinuousClock(),
        policy: WallpaperPalettePolicy = .default,
    ) {
        self.init(
            captureWallpaperImage: { displayBounds throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)? in
                let desktopLevel = CGWindowLevelForKey(.desktopWindow)
                let candidates = catalog.allWindows(options: [.spaces]).filter { window in
                    let matchesLevel = window.level == desktopLevel || window.level == desktopLevel + 1
                    let matchesTitle = (window.title?.hasPrefix("Wallpaper") ?? false) || window.title == "Desktop Picture"
                    let matchesDisplay = displayBounds.map { bounds in window.bounds.intersects(bounds) } ?? true
                    return (window.tags.contains(.desktopPicture) || matchesLevel || matchesTitle) && matchesDisplay && !window.bounds.isEmpty
                }
                let candidate =
                    if let displayBounds {
                        candidates.max { lhs, rhs in
                            let first = lhs.bounds.intersection(displayBounds)
                            let second = rhs.bounds.intersection(displayBounds)
                            return first.width * first.height < second.width * second.height
                        }
                    } else {
                        candidates.first
                    }
                guard let candidate else { return nil }
                let crop = displayBounds.map { candidate.bounds.intersection($0) }
                let captured = try await captureService.captureWindow(candidate.id, options: CaptureRequestOptions(sourceRect: crop))
                return (candidate.id, captured.image)
            },
            systemAccentSwatch: {
                let converted: CGColor? =
                    if let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
                        NSColor.controlAccentColor.cgColor.converted(to: linearSpace, intent: .defaultIntent, options: nil)
                    } else {
                        nil
                    }
                guard let components = converted?.components, components.count >= 3 else {
                    return fallbackAccentSwatch
                }
                return ImagePalette.Swatch(linearRGB: SIMD3(Float(components[0]), Float(components[1]), Float(components[2])), weight: 1)
            },
            imagingQueue: imagingQueue,
            clock: clock,
            policy: policy,
        )
    }

    package init(
        captureWallpaperImage: @escaping @Sendable (CGRect?) async throws(DomainError<WindowServerReason>) -> (windowID: CGWindowID, image: CGImage)? = { _ in nil },
        systemAccentSwatch: @escaping @MainActor @Sendable () -> ImagePalette.Swatch = { fallbackAccentSwatch },
        imagingQueue: ImagingQueue? = nil,
        clock: ClockType = ContinuousClock(),
        policy: WallpaperPalettePolicy = .default,
    ) {
        self.captureWallpaperImage = captureWallpaperImage
        self.systemAccentSwatch = systemAccentSwatch
        self.imagingQueue = imagingQueue
        self.clock = clock
        self.policy = policy
    }

    // --- [RESOLUTION]

    public func resolvePalette(
        mode: AccentMode,
        display: DisplayFrame? = nil,
        forceRefresh: Bool = false,
    ) async throws(DomainError<WindowServerReason>) -> ResolvedAccentPalette {
        switch mode {
            case .system:
                await systemFallbackPalette()
            case .custom(let primary, let secondary):
                ResolvedAccentPalette(
                    source: .custom,
                    primary: primary,
                    secondary: secondary,
                    palette: nil,
                )
            case .wallpaper:
                try await resolveWallpaperPalette(display: display, forceRefresh: forceRefresh)
        }
    }

    public func invalidateCache() {
        cache.withLock { current in
            current.removeAll()
        }
    }

    @MainActor
    private func systemFallbackPalette() -> ResolvedAccentPalette {
        ResolvedAccentPalette(
            source: .system,
            primary: systemAccentSwatch(),
            secondary: nil,
            palette: nil,
        )
    }

    private func resolveWallpaperPalette(
        display: DisplayFrame?,
        forceRefresh: Bool,
    ) async throws(DomainError<WindowServerReason>) -> ResolvedAccentPalette {
        let now = clock.now
        let cached = cache.withLock { current in current[display?.id] }
        if !forceRefresh, let cached, cached.bounds == display?.bounds, cached.sampleTime.duration(to: now) < policy.throttleInterval {
            return cached.palette
        }

        guard let wallpaper = try await captureWallpaperImage(display?.bounds) else {
            return await systemFallbackPalette()
        }

        do throws(DomainError<ImagingReason>) {
            guard
                let extracted = try ImagePalette.extract(
                    from: CIImage(cgImage: wallpaper.image),
                    count: policy.swatchCount,
                    context: imagingQueue?.ciContext,
                )
            else { return await systemFallbackPalette() }
            let resolved = ResolvedAccentPalette(
                source: .wallpaper(windowID: wallpaper.windowID),
                primary: extracted.accent,
                secondary: extracted.secondaryAccent,
                palette: extracted,
            )

            cache.withLock { current in
                current[display?.id] = (display?.bounds, clock.now, resolved)
            }
            return resolved
        } catch {
            throw DomainError<WindowServerReason>(subject: "wallpaper palette \(wallpaper.windowID)", reason: .imaging(error))
        }
    }
}
