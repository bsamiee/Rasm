internal import AppKit
public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol AccessibilityAppearances {
    @objc(_aquaAppearanceWithAccessibility:) optional func aqua(accessibility: Bool) -> NSAppearance?
    @objc(_darkAquaAppearanceWithAccessibility:) optional func darkAqua(accessibility: Bool) -> NSAppearance?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAppearance {
    package static func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> NSAppearance? {
        let appearances = NSAppearance.self as AnyObject
        return switch (colorScheme, contrast) {
        case (.dark, .increased): appearances.darkAqua?(accessibility: true) ?? NSAppearance(named: .accessibilityHighContrastDarkAqua)
        case (.dark, _): NSAppearance(named: .darkAqua)
        case (.light, .increased): appearances.aqua?(accessibility: true) ?? NSAppearance(named: .accessibilityHighContrastAqua)
        case (.light, _): NSAppearance(named: .aqua)
        @unknown default: NSAppearance(named: .aqua)
        }
    }
}

extension NSColor {
    package func resolvedPerceptualColor(in appearance: NSAppearance) -> PerceptualColor? {
        var resolved: PerceptualColor?
        appearance.performAsCurrentDrawingAppearance { resolved = PerceptualColor(cgColor: cgColor) }
        return resolved
    }
}

extension Contrast.Preference {
    public init(_ contrast: ColorSchemeContrast) {
        self =
            switch contrast {
            case .increased: .increased
            case .standard: .standard
            @unknown default: .standard
            }
    }
}

extension SwiftUI.Color {
    public func resolvedHDR(in environment: EnvironmentValues) -> ResolvedHDR {
        let native = NSColor(self)
        let appearance = self == Self(nsColor: native) ? NSAppearance.resolved(for: environment.colorScheme, contrast: environment.colorSchemeContrast) : nil
        return appearance.flatMap(native.resolvedPerceptualColor)?.resolved ?? resolveHDR(in: environment)
    }
}

extension PerceptualColor {
    public init(resolved: SwiftUI.Color.ResolvedHDR) {
        self.init(
            gamut: .sRGB, linear: SIMD3(Double(resolved.linearRed), Double(resolved.linearGreen), Double(resolved.linearBlue)), alpha: Double(resolved.opacity),
            headroom: resolved.headroom.map(Double.init))
    }

    public var resolved: SwiftUI.Color.ResolvedHDR {
        let rgb = linear(.sRGB)
        return SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: Float(rgb.x), green: Float(rgb.y), blue: Float(rgb.z), opacity: Float(alpha)), headroom: headroom.map(Float.init))
    }

    public var swiftUIColor: SwiftUI.Color { SwiftUI.Color(resolved) }
}
