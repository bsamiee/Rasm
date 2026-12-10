internal import AppKit
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Foundation
public import Imaging
internal import Synchronization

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

// --- [SERVICES] ------------------------------------------------------------------------

package struct WallpaperSource: Sendable {
    package var captureWallpaperImage: @Sendable (CGRect?) async throws(WindowServerError) -> (windowID: CGWindowID, image: CGImage)?
    package var systemAccentSwatch: @Sendable () -> ImagePalette.Swatch

    package init(
        captureWallpaperImage: @escaping @Sendable (CGRect?) async throws(WindowServerError) -> (windowID: CGWindowID, image: CGImage)? = { _ in nil },
        systemAccentSwatch: @escaping @Sendable () -> ImagePalette.Swatch = {
            ImagePalette.Swatch(linearRGB: SIMD3(0, 0.478, 1), weight: 1)
        },
    ) {
        self.captureWallpaperImage = captureWallpaperImage
        self.systemAccentSwatch = systemAccentSwatch
    }

    package static func live(captureService: CaptureService, catalog: WindowCatalog) -> Self {
        Self(
            captureWallpaperImage: { displayBounds throws(WindowServerError) -> (windowID: CGWindowID, image: CGImage)? in
                let desktopLevel = CGWindowLevelForKey(.desktopWindow)
                let candidate = catalog.allWindows(options: [.spaces]).first { window in
                    let matchesLevel = window.level == desktopLevel || window.level == desktopLevel + 1
                    let matchesTitle = (window.title?.hasPrefix("Wallpaper") ?? false) || window.title == "Desktop Picture"
                    let matchesDisplay = displayBounds.map { bounds in window.bounds.intersects(bounds) } ?? true
                    return (matchesLevel || matchesTitle) && matchesDisplay && !window.bounds.isEmpty
                }
                guard let candidate else { return nil }
                let captured = try await captureService.captureWindow(candidate.id)
                return (candidate.id, captured.image)
            },
            systemAccentSwatch: {
                let converted: CGColor? =
                    if let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
                        NSColor.controlAccentColor.cgColor.converted(to: linearSpace, intent: .defaultIntent, options: nil)
                    } else {
                        nil
                    }
                let components = converted?.components ?? [0, 0.478, 1, 1]
                let red = components.indices.contains(0) ? Float(components[0]) : 0
                let green = components.indices.contains(1) ? Float(components[1]) : 0.478
                let blue = components.indices.contains(2) ? Float(components[2]) : 1
                return ImagePalette.Swatch(linearRGB: SIMD3(red, green, blue), weight: 1)
            },
        )
    }
}

public final class WallpaperPaletteService<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
    // --- [STATE]

    private struct CacheState: Sendable {
        var lastSampleTime: ClockType.Instant?
        var cachedWallpaper: ResolvedAccentPalette?
    }

    // --- [PROPERTIES]

    private let source: WallpaperSource
    private let imagingQueue: ImagingQueue?
    private let clock: ClockType
    private let policy: WallpaperPalettePolicy
    private let cache = Mutex(CacheState())

    // --- [INITIALIZATION]

    public convenience init(
        captureService: CaptureService,
        catalog: WindowCatalog,
        imagingQueue: ImagingQueue? = nil,
        clock: ClockType = ContinuousClock(),
        policy: WallpaperPalettePolicy = .default,
    ) {
        self.init(
            source: .live(captureService: captureService, catalog: catalog),
            imagingQueue: imagingQueue,
            clock: clock,
            policy: policy,
        )
    }

    package init(
        source: WallpaperSource,
        imagingQueue: ImagingQueue? = nil,
        clock: ClockType = ContinuousClock(),
        policy: WallpaperPalettePolicy = .default,
    ) {
        self.source = source
        self.imagingQueue = imagingQueue
        self.clock = clock
        self.policy = policy
    }

    // --- [RESOLUTION]

    public func resolvePalette(
        mode: AccentMode,
        displayBounds: CGRect? = nil,
        forceRefresh: Bool = false,
    ) async throws(WindowServerError) -> ResolvedAccentPalette {
        switch mode {
            case .system:
                systemFallbackPalette()
            case .custom(let primary, let secondary):
                ResolvedAccentPalette(
                    source: .custom,
                    primary: primary,
                    secondary: secondary,
                    palette: nil,
                )
            case .wallpaper:
                try await resolveWallpaperPalette(displayBounds: displayBounds, forceRefresh: forceRefresh)
        }
    }

    public func invalidateCache() {
        cache.withLock { current in
            current.lastSampleTime = nil
            current.cachedWallpaper = nil
        }
    }

    private func systemFallbackPalette() -> ResolvedAccentPalette {
        ResolvedAccentPalette(
            source: .system,
            primary: source.systemAccentSwatch(),
            secondary: nil,
            palette: nil,
        )
    }

    private func resolveWallpaperPalette(
        displayBounds: CGRect?,
        forceRefresh: Bool,
    ) async throws(WindowServerError) -> ResolvedAccentPalette {
        let now = clock.now
        if !forceRefresh {
            let throttled = cache.withLock { current -> ResolvedAccentPalette? in
                guard let lastTime = current.lastSampleTime, let cached = current.cachedWallpaper else { return nil }
                return lastTime.duration(to: now) < policy.throttleInterval ? cached : nil
            }
            if let throttled {
                return throttled
            }
        }

        guard let wallpaper = try await source.captureWallpaperImage(displayBounds) else {
            return systemFallbackPalette()
        }

        do throws(ImagingError) {
            let extracted = try ImagePalette.extract(
                from: CIImage(cgImage: wallpaper.image),
                count: policy.swatchCount,
                context: imagingQueue?.ciContext,
            )
            let resolved =
                if let extracted {
                    ResolvedAccentPalette(
                        source: .wallpaper(windowID: wallpaper.windowID),
                        primary: extracted.accent,
                        secondary: extracted.secondaryAccent,
                        palette: extracted,
                    )
                } else {
                    systemFallbackPalette()
                }

            cache.withLock { current in
                current.lastSampleTime = clock.now
                current.cachedWallpaper = resolved
            }
            return resolved
        } catch {
            throw WindowServerError(subject: "wallpaper palette \(wallpaper.windowID)", reason: .foundation(error as NSError))
        }
    }
}
