internal import AppKit
public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol AccessibilityAppearances {
    @objc(_aquaAppearanceWithAccessibility:) optional func aqua(accessibility: Bool) -> NSAppearance?
    @objc(_darkAquaAppearanceWithAccessibility:) optional func darkAqua(accessibility: Bool) -> NSAppearance?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESOLUTION]

extension NSAppearance {
    private static let variants: [(scheme: ColorScheme, contrast: ColorSchemeContrast, names: [Name])] = [
        (.light, .standard, [.aqua, .vibrantLight]), (.dark, .standard, [.darkAqua, .vibrantDark]), (.light, .increased, [.accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight]),
        (.dark, .increased, [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark])
    ]
    private static let candidates = variants.flatMap(\.names)

    static func matches(_ name: Name?, scheme: ColorScheme, contrast: ColorSchemeContrast) -> Bool { name.map { name in names(for: scheme, contrast: contrast).contains(name) } ?? false }

    package func isCanonical(for scheme: ColorScheme, contrast: ColorSchemeContrast) -> Bool { !allowsVibrancy && name == Self.names(for: scheme, contrast: contrast).first }

    package static func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> NSAppearance? {
        func matching(_ appearance: NSAppearance) -> NSAppearance? { matches(appearance.bestMatch(from: candidates), scheme: colorScheme, contrast: contrast) ? appearance : nil }
        func replacement() -> NSAppearance? {
            let appearances = NSAppearance.self as AnyObject
            return switch (colorScheme, contrast) {
            case (_, .standard): names(for: colorScheme, contrast: contrast).first.flatMap(NSAppearance.init(named:))
            case (.light, .increased): appearances.aqua?(accessibility: true)
            case (.dark, .increased): appearances.darkAqua?(accessibility: true)
            @unknown default: nil
            }
        }
        return matching(currentDrawing()) ?? replacement().flatMap(matching)
    }

    private static func names(for scheme: ColorScheme, contrast: ColorSchemeContrast) -> [Name] { variants.first { variant in variant.scheme == scheme && variant.contrast == contrast }?.names ?? [] }
}

extension NSColor {
    package func resolvedPerceptualColor(in appearance: NSAppearance) -> PerceptualColor? {
        var resolved: PerceptualColor?
        appearance.performAsCurrentDrawingAppearance { resolved = PerceptualColor(cgColor: cgColor) }
        return resolved
    }
}

extension Contrast.Preference { public init(_ contrast: ColorSchemeContrast) { self = contrast == .increased ? .increased : .standard } }

extension SwiftUI.Color {
    public func resolvedHDR(in environment: EnvironmentValues) -> ResolvedHDR {
        let native = NSColor(self)
        let appearance = native.type == .catalog && self == Self(nsColor: native) ? NSAppearance.resolved(for: environment.colorScheme, contrast: environment.colorSchemeContrast) : nil
        return appearance.flatMap(native.resolvedPerceptualColor)?.resolved ?? resolveHDR(in: environment)
    }
}

// --- [CONVERSIONS]

extension SwiftUI.Color.ResolvedHDR { package var linearRGB: SIMD3<Float> { SIMD3(linearRed, linearGreen, linearBlue) } }

extension PerceptualColor {
    public init(resolved: SwiftUI.Color.ResolvedHDR) { self.init(gamut: .sRGB, linear: SIMD3(resolved.linearRGB), alpha: Double(resolved.opacity), headroom: resolved.headroom.map(Double.init)) }

    public var resolved: SwiftUI.Color.ResolvedHDR {
        let rgba = linearRGBA(.sRGB)
        return SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: rgba.x, green: rgba.y, blue: rgba.z, opacity: rgba.w), headroom: headroom.map(Float.init))
    }

    public var swiftUIColor: SwiftUI.Color { SwiftUI.Color(resolved) }

    package var nsColor: NSColor { NSColor(cgColor: cgColor) ?? NSColor(swiftUIColor) }
}
