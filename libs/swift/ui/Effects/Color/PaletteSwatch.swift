public import AppKit
internal import Color
internal import ColorUI
public import Imaging

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImagePalette.Swatch {
    @MainActor public static func system(_ color: NSColor = .controlAccentColor, appearance: NSAppearance? = nil, weight: Float = 1) -> Self? {
        color.resolvedPerceptualColor(in: appearance ?? NSApplication.shared.effectiveAppearance).map { Self(linearRGB: SIMD3<Float>($0.linear(.sRGB)), weight: weight) }
    }
}
