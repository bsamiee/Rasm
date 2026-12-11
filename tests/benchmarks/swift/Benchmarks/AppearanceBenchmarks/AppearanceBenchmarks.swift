internal import Color
internal import Benchmark
internal import BenchmarkSupport
internal import Foundation
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

private struct ColorBatchFixture: Sendable {
    let colors: [PerceptualColor]
    let partners: [PerceptualColor]
}

private struct SchemeSolveFixture: Sendable {
    let seeds: SchemeSeeds
    let variant: SchemeVariant
    let contrast: SchemeContrast
    let gamut: ColorGamut
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeColorBatch(for regime: Regime, easyCount: Int, hardCount: Int, seed: UInt64) -> ColorBatchFixture {
    let count: Int =
        switch regime {
            case .easy: easyCount
            case .hard: hardCount
        }
    var prng = DeterministicPRNG(seed: seed)
    let colors: [PerceptualColor] = (0..<count).map { _ in
        PerceptualColor(
            oklchLightness: prng.nextDouble(in: 0.12...0.92),
            chroma: prng.nextDouble(in: 0.02...0.26),
            hue: prng.nextDouble(in: 0...360),
        )
    }
    let partners: [PerceptualColor] = (0..<count).map { _ in
        PerceptualColor(
            oklchLightness: prng.nextDouble(in: 0.08...0.96),
            chroma: prng.nextDouble(in: 0.01...0.18),
            hue: prng.nextDouble(in: 0...360),
        )
    }
    return ColorBatchFixture(colors: colors, partners: partners)
}

private func makeSchemeFixture(for regime: Regime) -> SchemeSolveFixture {
    switch regime {
        case .easy:
            SchemeSolveFixture(
                seeds: SchemeSeeds(),
                variant: .fidelity,
                contrast: .standard,
                gamut: .sRGB,
            )
        case .hard:
            SchemeSolveFixture(
                seeds: SchemeSeeds(
                    light: PerceptualColor(oklchLightness: 0.88, chroma: 0.02, hue: 235),
                    dark: PerceptualColor(oklchLightness: 0.22, chroma: 0.02, hue: 235),
                    accent: PerceptualColor(oklchLightness: 0.58, chroma: 0.24, hue: 28),
                    success: PerceptualColor(oklchLightness: 0.62, chroma: 0.20, hue: 145),
                    warning: PerceptualColor(oklchLightness: 0.74, chroma: 0.19, hue: 82),
                    danger: PerceptualColor(oklchLightness: 0.56, chroma: 0.24, hue: 22),
                    info: PerceptualColor(oklchLightness: 0.60, chroma: 0.20, hue: 245),
                ),
                variant: .vibrant,
                contrast: .high,
                gamut: .displayP3,
            )
    }
}

// --- [WORKLOADS]

private func measureOKLCHAndGamutMapping(_ fixture: ColorBatchFixture) -> Digest {
    Digest.compute { digest in
        for (color, partner) in zip(fixture.colors, fixture.partners) {
            let lch = color.oklch
            let mapped = color.gamutMapped(to: .sRGB)
            let mixed = mapped.mixed(with: partner, ratio: 0.42, in: .oklch)
            let p3 = mixed.encoded(.displayP3)
            let rec2020 = mixed.encoded(.rec2020)
            digest.combine(lch.lightness)
            digest.combine(p3)
            digest.combine(rec2020)
        }
    }
}

private func measureDeltaEAndContrast(_ fixture: ColorBatchFixture) -> Digest {
    Digest.compute { digest in
        for (foreground, background) in zip(fixture.colors, fixture.partners) {
            let deOK = foreground.deltaE(to: background, method: .ok)
            let de76 = foreground.deltaE(to: background, method: .cie76)
            let de2000 = foreground.deltaE(to: background, method: .cie2000)
            let wcag = foreground.contrast(against: background, algorithm: .wcag21)
            let apca = foreground.contrast(against: background, algorithm: .apca)
            digest.combine(deOK)
            digest.combine(de76)
            digest.combine(de2000)
            digest.combine(wcag)
            digest.combine(apca)
        }
    }
}

private func measureCAM16AndHellwig(_ fixture: ColorBatchFixture) -> Digest {
    let conditions = ViewingConditions.srgb
    return Digest.compute { digest in
        for (color, partner) in zip(fixture.colors, fixture.partners) {
            let cam16 = conditions.correlates(of: color, model: .cam16)
            let restored = conditions.color(from: CAMInput(j: cam16.j, m: cam16.m, h: cam16.h), model: .cam16)
            let hellwig = conditions.correlates(of: color, model: .hellwig2022)
            let diff = conditions.difference(restored, partner)
            digest.combine(cam16.j)
            digest.combine(hellwig.m)
            digest.combine(diff)
        }
    }
}

private func measureColorDeficiency(_ fixture: ColorBatchFixture) -> Digest {
    let modes: [ColorDeficiency] = [
        .dichromacy(cone: .l),
        .dichromacy(cone: .m),
        .anomaly(cone: .m, severity: 0.65),
        .monochromacy,
    ]
    return Digest.compute { digest in
        for (index, pair) in zip(fixture.colors, fixture.partners).enumerated() {
            let mode = modes[index % modes.count]
            let simulated = mode.simulate(pair.0)
            let daltonized = mode.daltonize(pair.0)
            let confusable = ColorDeficiency.isConfusable(pair.0, pair.1, minimumDistance: PerceptualColor.jnd, method: .ok)
            digest.combine(simulated.xyz)
            digest.combine(daltonized.xyz)
            digest.combine(confusable)
        }
    }
}

private func measureContrastSolverScheme(_ fixture: SchemeSolveFixture) throws -> Digest {
    let solved = try SolvedColorScheme.solve(
        seeds: fixture.seeds,
        variant: fixture.variant,
        contrast: fixture.contrast,
        gamut: fixture.gamut,
    )
    let findings = solved.verify()
    verifyCondition(findings.isEmpty, label: "SolvedColorScheme.verify() zero findings")
    let scale = ColorScale.solve(
        seed: fixture.seeds.accent,
        backdrops: [solved.dark[.canvas], solved.dark[.surface]],
        targets: [.ui, .large, .text, .body],
        gamut: fixture.gamut,
    )
    return Digest.compute { digest in
        digest.combine(solved.light.values.count)
        digest.combine(solved.dark.values.count)
        digest.combine(solved.light.chart.count)
        digest.combine(scale.stops.count)
        digest.combine(solved.light[.accent].xyz)
        digest.combine(solved.dark[.foreground].xyz)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerRegimes(
        "Appearance/OKLCHGamutMix",
        profile: .cpu,
        maxIterations: 500,
        build: { regime in makeColorBatch(for: regime, easyCount: 64, hardCount: 2_048, seed: 0xC010_0001) },
        measure: measureOKLCHAndGamutMapping,
    )
    registerRegimes(
        "Appearance/DeltaEAndContrast",
        profile: .cpu,
        maxIterations: 500,
        build: { regime in makeColorBatch(for: regime, easyCount: 64, hardCount: 2_048, seed: 0xC010_0002) },
        measure: measureDeltaEAndContrast,
    )
    registerRegimes(
        "Appearance/CAM16AndHellwig",
        profile: .cpu,
        maxIterations: 500,
        build: { regime in makeColorBatch(for: regime, easyCount: 64, hardCount: 1_024, seed: 0xC010_0003) },
        measure: measureCAM16AndHellwig,
    )
    registerRegimes(
        "Appearance/ColorDeficiency",
        profile: .cpu,
        maxIterations: 500,
        build: { regime in makeColorBatch(for: regime, easyCount: 64, hardCount: 1_024, seed: 0xC010_0004) },
        measure: measureColorDeficiency,
    )
    registerRegimes(
        "Appearance/ContrastSolverScheme",
        profile: .alloc,
        maxIterations: 100,
        build: makeSchemeFixture,
        measure: measureContrastSolverScheme,
    )
}
