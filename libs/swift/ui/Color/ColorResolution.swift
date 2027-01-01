public import AppKit
public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol AccessibilityAppearances {
    @objc(_aquaAppearanceWithAccessibility:) optional func aqua(accessibility: Bool) -> NSAppearance?
    @objc(_darkAquaAppearanceWithAccessibility:) optional func darkAqua(accessibility: Bool) -> NSAppearance?
}

enum ColorSource: ShapeStyle, Hashable {
    case fixed(PerceptualColor)
    case style(SwiftUI.Color)
    case catalog(NSColor)

    init(_ color: SwiftUI.Color) {
        let native = NSColor(color)
        self = native.type == .catalog && color == SwiftUI.Color(nsColor: native) ? .catalog(native) : .style(color)
    }

    func sample(in environment: EnvironmentValues) -> PerceptualColor { read(in: environment, native: \.self, resolved: PerceptualColor.init(resolved:)) }

    func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { read(in: environment, native: \.resolved, resolved: \.self) }

    private func read<Value>(in environment: EnvironmentValues, native: (PerceptualColor) -> Value, resolved: (SwiftUI.Color.ResolvedHDR) -> Value) -> Value {
        switch self {
        case .fixed(let color): native(color)
        case .style(let color): resolved(color.resolveHDR(in: environment))
        case .catalog(let color):
            NSAppearance.resolved(for: environment.colorScheme, contrast: environment.colorSchemeContrast).flatMap(color.resolvedPerceptualColor).map(native)
                ?? resolved(SwiftUI.Color(nsColor: color).resolveHDR(in: environment))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESOLUTION] ----------------------------------------------------------------------

extension NSAppearance {
    private static let variants: [(scheme: ColorScheme, contrast: ColorSchemeContrast, opaque: Name, vibrant: Name)] = [
        (.light, .standard, .aqua, .vibrantLight), (.dark, .standard, .darkAqua, .vibrantDark), (.light, .increased, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight),
        (.dark, .increased, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark)
    ]
    private static let candidates = variants.flatMap { [$0.opaque, $0.vibrant] }

    private static func opaqueName(for scheme: ColorScheme, contrast: ColorSchemeContrast) -> Name? { variants.first { $0.scheme == scheme && $0.contrast == contrast }?.opaque }

    private static func traits(for name: Name?) -> (scheme: ColorScheme, contrast: ColorSchemeContrast)? { variants.first { name == $0.opaque || name == $0.vibrant }.map { ($0.scheme, $0.contrast) } }

    public var colorTraits: (scheme: ColorScheme, contrast: ColorSchemeContrast)? { Self.traits(for: name) ?? Self.traits(for: bestMatch(from: Self.candidates)) }

    static func matches(_ name: Name?, scheme: ColorScheme, contrast: ColorSchemeContrast) -> Bool { traits(for: name).map { $0.scheme == scheme && $0.contrast == contrast } ?? false }

    package func isCanonical(for scheme: ColorScheme, contrast: ColorSchemeContrast) -> Bool { !allowsVibrancy && name == Self.opaqueName(for: scheme, contrast: contrast) }

    public static func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> NSAppearance? {
        func matching(_ appearance: NSAppearance) -> NSAppearance? { matches(appearance.bestMatch(from: candidates), scheme: colorScheme, contrast: contrast) ? appearance : nil }
        func replacement() -> NSAppearance? {
            let appearances = NSAppearance.self as AnyObject
            return switch (colorScheme, contrast) {
            case (_, .standard): opaqueName(for: colorScheme, contrast: contrast).flatMap(NSAppearance.init(named:))
            case (.light, .increased): appearances.aqua?(accessibility: true)
            case (.dark, .increased): appearances.darkAqua?(accessibility: true)
            @unknown default: nil
            }
        }
        let drawing = currentDrawing()
        return matches(drawing.name, scheme: colorScheme, contrast: contrast) ? drawing : matching(drawing) ?? replacement().flatMap(matching)
    }
}

extension NSColor {
    public func resolvedPerceptualColor(in appearance: NSAppearance = .currentDrawing()) -> PerceptualColor? {
        switch type {
        case .componentBased: return PerceptualColor(cgColor: cgColor)
        case .pattern: return nil
        default:
            var resolved: PerceptualColor?
            appearance.performAsCurrentDrawingAppearance { resolved = PerceptualColor(cgColor: cgColor) }
            return resolved
        }
    }
}

extension Contrast.Preference { public init(_ contrast: ColorSchemeContrast) { self = contrast == .increased ? .increased : .standard } }

extension SwiftUI.Color {
    public init(resolving color: NSColor) { self = color.type == .catalog ? Self(ColorSource.catalog(color)) : Self(nsColor: color) }

    public func resolvedHDR(in environment: EnvironmentValues) -> ResolvedHDR { ColorSource(self).resolve(in: environment) }
}

// --- [CONVERSIONS] ---------------------------------------------------------------------

extension SwiftUI.Color.ResolvedHDR {
    public init(linearRGBA rgba: SIMD4<Float>, headroom: Float? = nil) { self.init(.init(colorSpace: .sRGBLinear, red: rgba.x, green: rgba.y, blue: rgba.z, opacity: rgba.w), headroom: headroom) }

    public var linearRGB: SIMD3<Float> { SIMD3(linearRed, linearGreen, linearBlue) }
    public var linearRGBA: SIMD4<Float> { SIMD4(linearRGB, opacity) }
}

extension PerceptualColor: ShapeStyle {
    public init(_ color: SwiftUI.Color, in environment: EnvironmentValues) { self = ColorSource(color).sample(in: environment) }

    public init(resolved: SwiftUI.Color.Resolved) { self.init(resolved: SwiftUI.Color.ResolvedHDR(resolved)) }

    public init(resolved: SwiftUI.Color.ResolvedHDR) { self.init(gamut: .sRGB, linearRGBA: resolved.linearRGBA, headroom: resolved.headroom.map(Double.init)) }

    public var resolved: SwiftUI.Color.ResolvedHDR { .init(linearRGBA: linearRGBA(.sRGB), headroom: headroom.map(Float.init)) }
    public var swiftUIColor: SwiftUI.Color { SwiftUI.Color(resolved) }
    public var nsColor: NSColor { NSColor(cgColor: cgColor) ?? NSColor(swiftUIColor) }

    public func resolve(in _: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { resolved }
}
