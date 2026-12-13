internal import Benchmark
internal import BenchmarkSupport
internal import Color
internal import Encoding
private import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let brandSeeds = SchemeSeeds(
    light: PerceptualColor(oklchLightness: 0.88, chroma: 0.02, hue: 235), dark: PerceptualColor(oklchLightness: 0.22, chroma: 0.02, hue: 235),
    accent: PerceptualColor(oklchLightness: 0.58, chroma: 0.24, hue: 28), success: PerceptualColor(oklchLightness: 0.62, chroma: 0.20, hue: 145),
    warning: PerceptualColor(oklchLightness: 0.74, chroma: 0.19, hue: 82), danger: PerceptualColor(oklchLightness: 0.56, chroma: 0.24, hue: 22),
    info: PerceptualColor(oklchLightness: 0.60, chroma: 0.20, hue: 245))

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage private struct AppearanceBenchmarkError: DomainError { @ErrorReason enum Reason { case color(ColorError) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func palette(_ count: Int, lightness: ClosedRange<Double>, chroma: ClosedRange<Double>, phase: Double) -> [PerceptualColor] {
    (0..<count).map { index in
        let turn = (Double(index) * 0.618_033_988_75 + phase).truncatingRemainder(dividingBy: 1)
        return PerceptualColor(
            oklchLightness: lightness.lowerBound + (lightness.upperBound - lightness.lowerBound) * turn, chroma: chroma.lowerBound + (chroma.upperBound - chroma.lowerBound) * (1 - turn),
            hue: turn * 360)
    }
}

private func pairs(_ count: Int) -> [(PerceptualColor, PerceptualColor)] {
    Array(zip(palette(count, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0), palette(count, lightness: 0.08...0.96, chroma: 0.01...0.18, phase: 0.37)))
}

// --- [WORKLOADS]

private func solved(variant: SchemeVariant, contrast: SchemeContrast, gamut: ColorGamut) throws(AppearanceBenchmarkError) -> SolvedColorScheme {
    try AppearanceBenchmarkError.catching(as: AppearanceBenchmarkError.Reason.color) { () throws(ColorError) in
        try SolvedColorScheme.solve(seeds: brandSeeds, variant: variant, contrast: contrast, gamut: gamut)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    let colors = 1_024
    let tags = ["colors": "\(colors)"]
    ColorGamut.allCases.forEach { gamut in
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
    MixColorSpace.allCases.forEach { space in
        Benchmark("PerceptualColor.mixed", configuration: .init(tags: tags.merging(["space": space.rawValue]) { _, stated in stated })) { _, input in
            blackHole(input.map { color, partner in color.mixed(with: partner, ratio: 0.42, in: space) })
        } setup: {
            pairs(colors)
        }
    }
    ColorDifferenceMethod.allCases.forEach { method in
        Benchmark("PerceptualColor.deltaE", configuration: .init(tags: tags.merging(["method": method.rawValue]) { _, stated in stated })) { _, input in
            blackHole(input.map { color, partner in color.deltaE(to: partner, method: method) })
        } setup: {
            pairs(colors)
        }
    }
    ContrastAlgorithm.allCases.forEach { algorithm in
        Benchmark("PerceptualColor.contrast", configuration: .init(tags: tags.merging(["algorithm": algorithm.rawValue]) { _, stated in stated })) { _, input in
            blackHole(input.map { color, partner in color.contrast(against: partner, algorithm: algorithm) })
        } setup: {
            pairs(colors)
        }
    }
    CAMModel.allCases.forEach { model in
        let tagged = tags.merging(["model": model.rawValue]) { _, stated in stated }
        Benchmark("ViewingConditions.correlates", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { color in ViewingConditions.srgb.correlates(of: color, model: model) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0)
        }
        Benchmark("ViewingConditions.color", configuration: .init(tags: tagged)) { _, input in
            blackHole(input.map { appearance in ViewingConditions.srgb.color(from: appearance, model: model) })
        } setup: {
            palette(colors, lightness: 0.12...0.92, chroma: 0.02...0.26, phase: 0).map { color in
                let correlates = ViewingConditions.srgb.correlates(of: color, model: model)
                return CAMInput(j: correlates.j, m: correlates.m, h: correlates.h)
            }
        }
    }
    Benchmark("ViewingConditions.difference", configuration: .init(tags: tags)) { _, input in
        blackHole(input.map { color, partner in ViewingConditions.srgb.difference(color, partner) })
    } setup: {
        pairs(colors)
    }
    let deficiencies: [(label: String, deficiency: ColorDeficiency)] =
        ConeType.allCases.flatMap { cone in [("dichromacy-\(cone.rawValue)", .dichromacy(cone: cone)), ("anomaly-\(cone.rawValue)", .anomaly(cone: cone, severity: 0.65))] } + [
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
    Benchmark("ColorDeficiency.isConfusable", configuration: .init(tags: tags)) { _, input in
        blackHole(input.map { color, partner in ColorDeficiency.isConfusable(color, partner) })
    } setup: {
        pairs(colors)
    }
    SchemeVariant.allCases.forEach { variant in
        SchemeContrast.allCases.forEach { contrast in
            [ColorGamut.sRGB, .displayP3].forEach { gamut in
                Benchmark("SolvedColorScheme.solve", configuration: .init(tags: ["variant": variant.rawValue, "contrast": contrast.rawValue, "gamut": gamut.rawValue])) { _ in
                    blackHole(try solved(variant: variant, contrast: contrast, gamut: gamut))
                }
            }
        }
    }
    Benchmark("ColorScale.solve") { _, backdrops in
        blackHole(ColorScale.solve(seed: brandSeeds.accent, backdrops: backdrops, targets: [.ui, .large, .text, .body], gamut: .displayP3))
    } setup: {
        let scheme = try solved(variant: .fidelity, contrast: .standard, gamut: .displayP3)
        return [scheme.dark[.canvas], scheme.dark[.surface], scheme.light[.canvas], scheme.light[.surface]]
    }
}
