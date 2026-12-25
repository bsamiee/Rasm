internal import Benchmark
internal import BenchmarkSupport
internal import Color
internal import Encoding
private import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError private enum AppearanceBenchmarkError { case color(ColorError) }

// --- [FIXTURES] ------------------------------------------------------------------------

private let brandSeeds = SolvedColorScheme.Seeds(
    light: PerceptualColor(oklch: .init(lightness: 0.88, chroma: 0.02, hue: 235)), dark: PerceptualColor(oklch: .init(lightness: 0.22, chroma: 0.02, hue: 235)),
    accent: PerceptualColor(oklch: .init(lightness: 0.58, chroma: 0.24, hue: 28)), success: PerceptualColor(oklch: .init(lightness: 0.62, chroma: 0.20, hue: 145)),
    warning: PerceptualColor(oklch: .init(lightness: 0.74, chroma: 0.19, hue: 82)), destructive: PerceptualColor(oklch: .init(lightness: 0.56, chroma: 0.24, hue: 22)),
    info: PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.20, hue: 245)))

private func palette(_ count: Int, lightness: ClosedRange<Double>, chroma: ClosedRange<Double>, phase: Double) -> [PerceptualColor] {
    (0..<count).map { index in
        let turn = (Double(index) * 0.618_033_988_75 + phase).truncatingRemainder(dividingBy: 1)
        return PerceptualColor(
            oklch: .init(
                lightness: lightness.lowerBound + (lightness.upperBound - lightness.lowerBound) * turn, chroma: chroma.lowerBound + (chroma.upperBound - chroma.lowerBound) * (1 - turn),
                hue: turn * 360))
    }
}

private func pairs(_ count: Int) -> [(PerceptualColor, PerceptualColor)] {
    Array(zip(palette(count, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0), palette(count, lightness: 0.08...0.96, chroma: 0.01...0.18, phase: 0.37)))
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

private func solved(variant: SolvedColorScheme.Variant, contrast: Contrast.Preference, gamut: Gamut) throws(AppearanceBenchmarkError) -> SolvedColorScheme {
    try AppearanceBenchmarkError.catching(SolvedColorScheme(.init(seeds: brandSeeds, variant: variant, contrast: contrast, gamut: gamut)), as: AppearanceBenchmarkError.color)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    let colors = 1_024
    let tags = ["colors": "\(colors)"]
    Gamut.allCases.forEach { gamut in
        let tagged = tags.merging(["gamut": gamut.rawValue]) { _, stated in stated }
        Benchmark("PerceptualColor.gamutMapped", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { color in color.gamutMapped(to: gamut) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.32, phase: 0)
        }
        Benchmark("PerceptualColor.encoded", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { color in color.encoded(gamut) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0).map { color in color.gamutMapped(to: gamut) }
        }
    }
    let spaces: [(label: String, space: PerceptualColor.Interpolation)] = [("oklab", .oklab), ("oklch", .oklch()), ("linear", .linear), ("encoded", .encoded(.sRGB))]
    spaces.forEach { label, space in
        Benchmark("PerceptualColor.mixed", configuration: .init(tags: tags.merging(["space": label]) { _, stated in stated })) { _, input in
            blackHole(input.map { color, partner in color.mixed(with: partner, ratio: 0.42, in: space) })
        } setup: {
            pairs(colors)
        }
    }
    let methods: [(label: String, method: PerceptualColor.Difference)] = [("ok", .ok), ("cie76", .cie76), ("cie2000", .cie2000), ("cam16", .cam16(.srgb))]
    methods.forEach { label, method in
        Benchmark("PerceptualColor.deltaE", configuration: .init(tags: tags.merging(["method": label]) { _, stated in stated })) { _, input in
            blackHole(input.map { color, partner in color.deltaE(to: partner, method: method) })
        } setup: {
            pairs(colors)
        }
    }
    Contrast.Algorithm.allCases.forEach { algorithm in
        Benchmark("PerceptualColor.contrast", configuration: .init(tags: tags.merging(["algorithm": algorithm.rawValue]) { _, stated in stated })) { _, input in
            blackHole(input.map { color, partner in color.contrast(against: partner, algorithm: algorithm) })
        } setup: {
            pairs(colors)
        }
    }
    ViewingConditions.Model.allCases.forEach { model in
        let tagged = tags.merging(["model": model.rawValue]) { _, stated in stated }
        Benchmark("ViewingConditions.correlates", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { color in ViewingConditions.sRGB.correlates(of: color, model: model) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0)
        }
        Benchmark("ViewingConditions.color", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { appearance in ViewingConditions.sRGB.color(.lightness(appearance.lightness), .colorfulness(appearance.colorfulness), .angle(appearance.hue), model: model) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0).map { color in ViewingConditions.sRGB.correlates(of: color, model: model) }
        }
    }
    let deficiencies: [(label: String, deficiency: ColorDeficiency)] =
        ColorDeficiency.Cone.allCases.flatMap { cone in [("dichromacy-\(cone.rawValue)", .dichromacy(cone: cone)), ("anomaly-\(cone.rawValue)", .anomaly(cone: cone, severity: 0.65))] } + [
            ("monochromacy", .monochromacy)
        ]
    deficiencies.forEach { label, deficiency in
        let tagged = tags.merging(["deficiency": label]) { _, stated in stated }
        Benchmark("ColorDeficiency.simulate", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map(deficiency.simulate))
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0)
        }
        Benchmark("ColorDeficiency.daltonize", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { color in deficiency.daltonize(color) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0)
        }
    }
    Benchmark("PerceptualColor.isConfusable", configuration: .init(tags: tags)) { _, input in
        blackHole(input.map { color, partner in color.isConfusable(with: partner) })
    } setup: {
        pairs(colors)
    }
    SolvedColorScheme.Variant.allCases.forEach { variant in
        Contrast.Preference.allCases.forEach { contrast in
            [Gamut.sRGB, .displayP3].forEach { gamut in
                Benchmark("SolvedColorScheme.init", configuration: .init(tags: ["variant": variant.rawValue, "contrast": contrast.rawValue, "gamut": gamut.rawValue])) { _ in
                    blackHole(try solved(variant: variant, contrast: contrast, gamut: gamut))
                }
            }
        }
    }
    Benchmark("PerceptualColor.tones") { _, backdrops in
        blackHole(brandSeeds.accent.tones([.ui, .large, .text, .body], against: backdrops, in: .displayP3))
    } setup: {
        let scheme = try solved(variant: .fidelity, contrast: .standard, gamut: .displayP3)
        return [scheme.dark[.canvas], scheme.dark[.surface], scheme.light[.canvas], scheme.light[.surface]]
    }
}
