internal import BenchmarkSupport
internal import Color
internal import Foundation
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let brand = SolvedColorScheme.Seeds(
    light: PerceptualColor(oklch: .init(lightness: 0.88, chroma: 0.02, hue: 235)), dark: PerceptualColor(oklch: .init(lightness: 0.22, chroma: 0.02, hue: 235)),
    accent: PerceptualColor(oklch: .init(lightness: 0.58, chroma: 0.24, hue: 28)), success: PerceptualColor(oklch: .init(lightness: 0.62, chroma: 0.20, hue: 145)),
    warning: PerceptualColor(oklch: .init(lightness: 0.74, chroma: 0.19, hue: 82)), destructive: PerceptualColor(oklch: .init(lightness: 0.56, chroma: 0.24, hue: 22)),
    info: PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.20, hue: 245)))

private func contrast(_ role: SolvedColorScheme.Role, in appearance: SolvedColorScheme.Appearance) -> Double {
    func luminance(_ color: PerceptualColor) -> Double { simd_dot(simd_clamp(appearance.viewing.corresponding(color).linear(.sRGB), .zero, .one), SIMD3(0.2126, 0.7152, 0.0722)) + 0.05 }
    let canvas = appearance[.canvas]
    let (ink, paper) = (luminance(appearance[role].composited(over: canvas)), luminance(canvas))
    return max(ink, paper) / min(ink, paper)
}

private func isOnBoundary(of gamut: Gamut, _ color: PerceptualColor, _ mapped: PerceptualColor) -> Bool {
    let linear = mapped.linear(gamut)
    let nearest = min(linear.min(), 1 - linear.max())
    let moved: Double = abs(mapped.oklch.lightness - color.oklch.lightness)
    return moved < 0.02 && nearest > -1e-9 && nearest < 1e-3
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    let palettes: [(regime: String, gamut: Gamut, chroma: Double)] = [("inside", .sRGB, 0.02), ("outside", .sRGB, 0.32), ("outside-p3", .displayP3, 0.32)]
    palettes.forEach { regime, gamut, chroma in
        let isInside = { @Sendable (color: PerceptualColor) in color.linear(gamut).min() >= 0 && color.linear(gamut).max() <= 1 }
        BenchmarkCase(
            "map-gamut", regime, 1_024, "colors", moves: [.instructions, .timed],
            input: { count in
                let colors = (0...).lazy.map { index in
                    let turn = (Double(index) * 0.618_033_988_75).truncatingRemainder(dividingBy: 1)
                    return PerceptualColor(oklch: .init(lightness: 0.35 + 0.4 * turn, chroma: chroma, hue: turn * 360))
                }
                return gamut == .sRGB ? Array(colors.prefix(count)) : Array(colors.filter { color in !isInside(color) }.prefix(count))
            }, run: .synchronous { colors in colors.map { color in color.gamutMapped(to: gamut) } }
        ) { colors, mapped in colors.elementsEqual(mapped) { color, mapped in isInside(color) ? color == mapped : isOnBoundary(of: gamut, color, mapped) } }.register()
    }

    Contrast.Preference.allCases.forEach { preference in
        BenchmarkCase(
            "solve-scheme", preference.rawValue, 1, "scheme", moves: [.instructions, .timed], input: { _ in SolvedColorScheme.Configuration(seeds: brand, contrast: preference) },
            run: .synchronous { configuration in try SolvedColorScheme(configuration) }
        ) { configuration, scheme in
            [SolvedColorScheme.Role.primary, .accent].allSatisfy { role in
                configuration.contrast(of: role)?.wcag21.map { minimum in [scheme.light, scheme.dark].allSatisfy { appearance in contrast(role, in: appearance) >= minimum } } ?? false
            }
        }.register()
    }
}
