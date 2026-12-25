internal import BenchmarkSupport
internal import Color
internal import Foundation
internal import simd

// --- [INPUTS] --------------------------------------------------------------------------

private let brand = SolvedColorScheme.Seeds(
    light: PerceptualColor(oklch: .init(lightness: 0.88, chroma: 0.02, hue: 235)), dark: PerceptualColor(oklch: .init(lightness: 0.22, chroma: 0.02, hue: 235)),
    accent: PerceptualColor(oklch: .init(lightness: 0.58, chroma: 0.24, hue: 28)), success: PerceptualColor(oklch: .init(lightness: 0.62, chroma: 0.20, hue: 145)),
    warning: PerceptualColor(oklch: .init(lightness: 0.74, chroma: 0.19, hue: 82)), destructive: PerceptualColor(oklch: .init(lightness: 0.56, chroma: 0.24, hue: 22)),
    info: PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.20, hue: 245)))

private func palette(_ count: Int, chroma: Double) -> [PerceptualColor] {
    (0..<count).map { index in
        let turn = (Double(index) * 0.618_033_988_75).truncatingRemainder(dividingBy: 1)
        return PerceptualColor(oklch: .init(lightness: 0.35 + 0.4 * turn, chroma: chroma, hue: turn * 360))
    }
}

private func contrast(_ first: PerceptualColor, _ second: PerceptualColor) -> Double {
    let luminances = [first, second].map { color in simd_dot(simd_clamp(color.linear(.sRGB), .zero, .one), SIMD3(0.2126, 0.7152, 0.0722)) + 0.05 }.sorted()
    return luminances[1] / luminances[0]
}

private func isUntouched(_ color: PerceptualColor, _ mapped: PerceptualColor) -> Bool { mapped == color }

private func isOnBoundary(_ color: PerceptualColor, _ mapped: PerceptualColor) -> Bool {
    let linear = mapped.linear(.sRGB)
    let distances: [Double] = [linear.min(), 1 - linear.max()]
    let nearest: Double = distances.min() ?? .nan
    let moved: Double = abs(mapped.oklch.lightness - color.oklch.lightness)
    return moved < 0.02 && nearest > -1e-9 && nearest < 1e-3
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [(regime: "inside", chroma: 0.02), (regime: "outside", chroma: 0.32)].forEach { regime, chroma in
        BenchmarkCase("map-gamut", regime, 1_024, "colors", moves: [.instructions, .timed]) { count in
            palette(count, chroma: chroma)
        } run: { colors in
            colors.map { color in color.gamutMapped(to: .sRGB) }
        } check: { colors, mapped in
            colors.count == mapped.count && zip(colors, mapped).allSatisfy(regime == "outside" ? isOnBoundary : isUntouched)
        }.register()
    }
    Contrast.Preference.allCases.forEach { preference in
        BenchmarkCase("solve-scheme", preference.rawValue, 1, "scheme", moves: [.instructions, .timed]) { _ in
            SolvedColorScheme.Configuration(seeds: brand, contrast: preference)
        } run: { configuration in
            try SolvedColorScheme(configuration)
        } check: { _, scheme in
            [scheme.light, scheme.dark].allSatisfy { roles in contrast(roles[.primary], roles[.canvas]) >= 7 && contrast(roles[.accent], roles[.canvas]) >= 4.5 }
        }.register()
    }
}
