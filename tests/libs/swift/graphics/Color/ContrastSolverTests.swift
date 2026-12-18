internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Color

// --- [OPERATIONS] ----------------------------------------------------------------------

struct ContrastSolverTests {
    @Test func narrowContrastIntervalRequiresBothBackdropsAndTheClosestPassingShade() throws {
        let ink = PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.26))
        let minimum = 4.5
        let requirement = ContrastRequirement(wcag21: minimum)
        let solution = ink.withContrast(against: [.black, .white], requirement: requirement)
        switch solution {
        case .solved(let shade):
            let onBlack = try #require(shade.contrast(against: .black))
            let onWhite = try #require(shade.contrast(against: .white))
            #expect(onBlack >= minimum)
            #expect(onWhite >= minimum)
            #expect(abs(onWhite - minimum) < 1e-5)
        case .closest: Issue.record("Both backdrops admit a passing shade. The solver returned \(solution).")
        }
    }

    @Test func impossibleContrastTargetReportsTheBestMarginAcrossBothBackdrops() {
        let ink = PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.26))
        let minimum = 4.6
        let solution = ink.withContrast(against: [.black, .white], requirement: ContrastRequirement(wcag21: minimum))
        switch solution {
        case .closest(let shade, let margin):
            let balancedRatio = sqrt(21.0)
            #expect(abs(shade.luminance - (balancedRatio - 1) * 0.05) < 1e-5)
            #expect(abs(margin - balancedRatio / minimum) < 1e-5)
        case .solved: Issue.record("The solver returned \(solution) for an infeasible contrast ratio.")
        }
    }

    @Test(arguments: [SchemeVariant.fidelity, .tonal, .vibrant], SchemeContrast.allCases) func chromaticVariantsKeepBodyInkReadableInBothModes(variant: SchemeVariant, contrast: SchemeContrast) throws
    {
        let scheme = try SolvedColorScheme.derive(variant: variant, contrast: contrast)
        let modes: [(roles: SolvedSchemeRoles, viewing: ViewingConditions)] = [(scheme.light, scheme.lightViewing), (scheme.dark, scheme.darkViewing)]
        try modes.forEach { roles, viewing in
            let canvas = roles[.canvas]
            let foreground = roles[.foreground]
            let reading = try #require(foreground.contrast(against: canvas, view: viewing.sight.view))
            #expect(reading >= 7)
        }
    }

    @Test(arguments: SchemeMode.allCases, SchemeContrast.allCases) func monochromeVariantSolvesAndRecoversFromMidGraySeeds(mode: SchemeMode, contrast: SchemeContrast) throws {
        let tightMonoSeeds = SchemeSeeds(
            light: PerceptualColor(oklchLightness: mode == .light ? 0.62 : 1.0, chroma: 0.12, hue: 210), dark: PerceptualColor(oklchLightness: mode == .dark ? 0.38 : 0.15, chroma: 0.12, hue: 30),
            accent: PerceptualColor(oklchLightness: 0.50, chroma: 0.22, hue: 340))
        let solved = try SolvedColorScheme.solve(mode: mode, seeds: tightMonoSeeds, variant: .monochrome, contrast: contrast)
        let roles = solved.roles(for: mode)
        let allAchromatic = SchemeRoleKey.allCases.allSatisfy { role in roles[role].oklch.chroma <= 5e-3 }

        let apcaContrast: Double = abs(try #require(roles[.foreground].contrast(against: roles[.canvas], algorithm: .apca)))
        let wcagContrast = try #require(roles[.foreground].contrast(against: roles[.canvas], algorithm: .wcag21))
        let apcaMinimum: Double = 75
        #expect(solved.verify().isEmpty)
        #expect(allAchromatic)
        #expect(wcagContrast >= 7)
        #expect(apcaContrast >= apcaMinimum)
        #expect(mode == .light ? solved.seeds.dark == tightMonoSeeds.dark : solved.seeds.light == tightMonoSeeds.light)
    }

    @Test(arguments: [ColorGamut.displayP3, .rec2020]) func extremeGamutCuspSeedsSolveAndVerifyInsideTargetGamut(gamut: ColorGamut) throws {
        let redCusp = gamut.findCuspOKLCH(hueDegrees: 29.2)
        let greenCusp = gamut.findCuspOKLCH(hueDegrees: 142.5)
        let cuspSeeds = SchemeSeeds(
            accent: PerceptualColor(oklchLightness: redCusp.lightness, chroma: redCusp.chroma, hue: 29.2),
            success: PerceptualColor(oklchLightness: greenCusp.lightness, chroma: greenCusp.chroma, hue: 142.5),
            danger: PerceptualColor(oklchLightness: redCusp.lightness, chroma: redCusp.chroma, hue: 29.2))
        let solved = try SolvedColorScheme.solve(mode: .dark, seeds: cuspSeeds, variant: .vibrant, contrast: .standard, gamut: gamut)
        let allInGamut = SchemeRoleKey.allCases.allSatisfy { role in solved.light[role].inGamut(gamut, epsilon: 1e-4) && solved.dark[role].inGamut(gamut, epsilon: 1e-4) }
        let passed = solved.verify().isEmpty && allInGamut

        #expect(passed)
    }

    @Test func tightLowContrastSeedsRecoverValidSolvedScheme() throws {
        let tightDarkSeeds = SchemeSeeds(
            dark: PerceptualColor(oklchLightness: 0.42, chroma: 0.01, hue: 260), accent: PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.42, 0.44, 0.52)),
            danger: PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.65, 0.36, 0.36)))
        let tightLightSeeds = SchemeSeeds(light: PerceptualColor(oklchLightness: 0.78, chroma: 0.01, hue: 260))
        let solvedDark = try SolvedColorScheme.solve(mode: .dark, seeds: tightDarkSeeds, contrast: .standard, gamut: .displayP3)
        let solvedLight = try SolvedColorScheme.solve(mode: .light, seeds: tightLightSeeds, contrast: .standard, gamut: .displayP3)
        let darkPrimaryContrast = try #require(solvedDark.dark[.foreground].contrast(against: solvedDark.dark[.canvas], algorithm: .wcag21))
        let lightPrimaryContrast = try #require(solvedLight.light[.foreground].contrast(against: solvedLight.light[.canvas], algorithm: .wcag21))
        let darkValid = darkPrimaryContrast >= 7.0
        let lightValid = lightPrimaryContrast >= 7.0

        #expect(darkValid)
        #expect(lightValid)
    }

    @Test(arguments: SchemeContrast.allCases) func twoModeSolveMovesBothInfeasibleCanvasesWithoutResettingSeedHues(contrast: SchemeContrast) throws {
        let seeds = SchemeSeeds(
            light: PerceptualColor(oklchLightness: 0.52, chroma: 0, hue: nil), dark: PerceptualColor(oklchLightness: 0.49, chroma: 0, hue: nil),
            accent: PerceptualColor(oklchLightness: 0.56, chroma: 0.1, hue: 95))
        #expect(throws: ColorError.self) { try SolvedColorScheme.derive(seeds: seeds, variant: .monochrome, contrast: contrast) }
        #expect(throws: ColorError.self) { try SolvedColorScheme.solve(mode: .light, seeds: seeds, variant: .monochrome, contrast: contrast) }
        #expect(throws: ColorError.self) { try SolvedColorScheme.solve(mode: .dark, seeds: seeds, variant: .monochrome, contrast: contrast) }
        let solved = try SolvedColorScheme.solve(seeds: seeds, variant: .monochrome, contrast: contrast)

        #expect(solved.verify().isEmpty)
        #expect(solved.seeds.light.oklch.lightness > seeds.light.oklch.lightness)
        #expect(solved.seeds.dark.oklch.lightness < seeds.dark.oklch.lightness)
        expectNoDifference(solved.seeds.accent, seeds.accent)
        expectNoDifference(solved.contrast, contrast)
    }

    @Test func unsatisfiableDistinctionReportsTypedColorError() throws {
        let failure = #expect(throws: ColorError.self) { try SolvedColorScheme.derive(distinction: 1.0) }
        let error = try #require(failure)
        switch error.reason {
        case .unverified(.contrast(_, _, _, _, let measured, let minimum)): #expect(minimum > measured)
        case .unverified(.distinction(_, _, _, let distance, let minimum)): #expect(minimum > distance)
        case .unverified(.gamut): Issue.record("Expected the infeasible distinction requirement to be reported.")
        }
    }
}
