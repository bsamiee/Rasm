@testable internal import Appearance
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ContrastSolverTests {
    @Test
    func defaultSolvedSchemePassesAllVerificationChecks() throws {
        let scheme = try SolvedColorScheme.derive()
        let findings = scheme.verify()
        let passed = findings.isEmpty

        #expect(passed)
    }

    @Test(arguments: [SchemeVariant.fidelity, .tonal, .vibrant])
    func chromaticVariantsVerifyDirectlyUnderStandardAndHighContrast(variant: SchemeVariant) throws {
        let standard = try SolvedColorScheme.derive(variant: variant, contrast: .standard)
        let high = try SolvedColorScheme.derive(variant: variant, contrast: .high)
        let bothClean = standard.verify().isEmpty && high.verify().isEmpty

        #expect(bothClean)
    }

    @Test(arguments: SchemeMode.allCases, SchemeContrast.allCases)
    func monochromeVariantSolvesAndRecoversFromMidGraySeeds(mode: SchemeMode, contrast: SchemeContrast) throws {
        let tightMonoSeeds = SchemeSeeds(
            light: PerceptualColor(oklchLightness: mode == .light ? 0.62 : 1.0, chroma: 0.12, hue: 210),
            dark: PerceptualColor(oklchLightness: mode == .dark ? 0.38 : 0.15, chroma: 0.12, hue: 30),
            accent: PerceptualColor(oklchLightness: 0.50, chroma: 0.22, hue: 340),
        )
        let solved = try SolvedColorScheme.solve(mode: mode, seeds: tightMonoSeeds, variant: .monochrome, contrast: contrast)
        let roles = solved.roles(for: mode)
        let allAchromatic = SchemeRoleKey.allCases.allSatisfy { role in roles[role].oklch.chroma <= 5e-3 }

        #expect(solved.verify().isEmpty)
        #expect(allAchromatic)
        #expect(roles[.foreground].contrast(against: roles[.canvas], algorithm: .wcag21) >= 7)
        #expect(abs(roles[.foreground].contrast(against: roles[.canvas], algorithm: .apca)) >= 75)
        #expect(mode == .light ? solved.seeds.dark == tightMonoSeeds.dark : solved.seeds.light == tightMonoSeeds.light)
    }

    @Test(arguments: [ColorGamut.displayP3, .rec2020])
    func extremeGamutCuspSeedsSolveAndVerifyInsideTargetGamut(gamut: ColorGamut) throws {
        let redCusp = gamut.findCuspOKLCH(hueDegrees: 29.2)
        let greenCusp = gamut.findCuspOKLCH(hueDegrees: 142.5)
        let cuspSeeds = SchemeSeeds(
            accent: PerceptualColor(oklchLightness: redCusp.lightness, chroma: redCusp.chroma, hue: 29.2),
            success: PerceptualColor(oklchLightness: greenCusp.lightness, chroma: greenCusp.chroma, hue: 142.5),
            danger: PerceptualColor(oklchLightness: redCusp.lightness, chroma: redCusp.chroma, hue: 29.2),
        )
        let solved = try SolvedColorScheme.solve(mode: .dark, seeds: cuspSeeds, variant: .vibrant, contrast: .standard, gamut: gamut)
        let allInGamut = SchemeRoleKey.allCases.allSatisfy { role in
            solved.light[role].inGamut(gamut, epsilon: 1e-4) && solved.dark[role].inGamut(gamut, epsilon: 1e-4)
        }
        let passed = solved.verify().isEmpty && allInGamut

        #expect(passed)
    }

    @Test
    func tightLowContrastSeedsRecoverValidSolvedScheme() throws {
        let tightDarkSeeds = SchemeSeeds(
            dark: PerceptualColor(oklchLightness: 0.42, chroma: 0.01, hue: 260),
            accent: PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.42, 0.44, 0.52)),
            danger: PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.65, 0.36, 0.36)),
        )
        let tightLightSeeds = SchemeSeeds(
            light: PerceptualColor(oklchLightness: 0.78, chroma: 0.01, hue: 260)
        )
        let solvedDark = try SolvedColorScheme.solve(mode: .dark, seeds: tightDarkSeeds, contrast: .standard, gamut: .displayP3)
        let solvedLight = try SolvedColorScheme.solve(mode: .light, seeds: tightLightSeeds, contrast: .standard, gamut: .displayP3)
        let darkPrimaryContrast = solvedDark.dark[.foreground].contrast(against: solvedDark.dark[.canvas], algorithm: .wcag21)
        let lightPrimaryContrast = solvedLight.light[.foreground].contrast(against: solvedLight.light[.canvas], algorithm: .wcag21)
        let darkValid = darkPrimaryContrast >= 7.0
        let lightValid = lightPrimaryContrast >= 7.0

        #expect(darkValid)
        #expect(lightValid)
    }

    @Test(arguments: SchemeContrast.allCases)
    func twoModeSolveMovesBothInfeasibleCanvasesWithoutResettingSeedHues(contrast: SchemeContrast) throws {
        let seeds = SchemeSeeds(
            light: PerceptualColor(oklchLightness: 0.52, chroma: 0, hue: nil),
            dark: PerceptualColor(oklchLightness: 0.49, chroma: 0, hue: nil),
            accent: PerceptualColor(oklchLightness: 0.56, chroma: 0.1, hue: 95),
        )
        #expect(throws: ColorError.self) {
            try SolvedColorScheme.derive(seeds: seeds, variant: .monochrome, contrast: contrast)
        }
        #expect(throws: ColorError.self) {
            try SolvedColorScheme.solve(mode: .light, seeds: seeds, variant: .monochrome, contrast: contrast)
        }
        #expect(throws: ColorError.self) {
            try SolvedColorScheme.solve(mode: .dark, seeds: seeds, variant: .monochrome, contrast: contrast)
        }
        let solved = try SolvedColorScheme.solve(seeds: seeds, variant: .monochrome, contrast: contrast)

        #expect(solved.verify().isEmpty)
        #expect(solved.seeds.light.oklch.lightness > seeds.light.oklch.lightness)
        #expect(solved.seeds.dark.oklch.lightness < seeds.dark.oklch.lightness)
        #expect(solved.seeds.accent == seeds.accent)
        #expect(solved.contrast == contrast)
    }

    @Test
    func unsatisfiableDistinctionReportsTypedColorError() throws {
        let failure = #expect(throws: ColorError.self) {
            try SolvedColorScheme.derive(distinction: 1.0)
        }
        let error = try #require(failure)
        switch error.reason {
            case .unsolvedContrast(let residual): #expect(residual > 0)
        }
        #expect(!error.subject.isEmpty)
    }

    @Test
    func paletteSolvesBothModesAndRetainsCustomSeeds() throws {
        let seeds = SchemeSeeds(
            dark: PerceptualColor(oklchLightness: 0.42, chroma: 0.01, hue: 260),
            accent: PerceptualColor(oklchLightness: 0.60, chroma: 0.11, hue: 165),
        )
        let palette = try Palette(seeds: seeds)
        #expect(palette.standardScheme.verify().isEmpty)
        #expect(palette.highContrastScheme.verify().isEmpty)
        #expect(palette.standardScheme.seeds.accent == seeds.accent)
        #expect(palette.highContrastScheme.seeds.accent == seeds.accent)
        #expect(palette.highContrastScheme.contrast == .high)
        #expect(palette.standardScheme.contrast == .standard)
    }

    @Test
    func paletteCoversAllNineteenRolesWithJndWashesAndPromotesForegroundContrast() {
        let palette = Palette.default
        let resolvedDark = palette.resolved(for: .dark, contrast: .standard)
        let resolvedLightHigh = palette.resolved(for: .light, contrast: .increased)
        let darkHover = resolvedDark[.hover].composited(over: resolvedDark[.surface])
        let darkPressed = resolvedDark[.pressed].composited(over: resolvedDark[.surface])
        let surfaceHoverGap = darkHover.deltaE(to: resolvedDark[.surface], method: .ok)
        let surfacePressedGap = darkPressed.deltaE(to: resolvedDark[.surface], method: .ok)
        let hoverPressedGap = darkPressed.deltaE(to: darkHover, method: .ok)
        let weakText = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.55, 0.55, 0.60))
        let solvedHighInk = palette.foreground(weakText, on: resolvedLightHigh[.panel], requirement: .text, contrast: .increased)
        let measured = solvedHighInk.contrast(against: resolvedLightHigh[.panel], algorithm: .wcag21)
        let roles = Set(Palette.Role.allCases)
        let washes = Set(Palette.InteractionWash.allCases)
        let resolvedDarkFull = Set(resolvedDark.colors.keys) == roles
        let resolvedLightFull = Set(resolvedLightHigh.colors.keys) == roles
        let washesComplete = Set(resolvedDark.washes.keys) == washes
        let hasChartSeries = !resolvedDark.chartSeries.isEmpty
        let jndSeparated =
            surfaceHoverGap >= PerceptualColor.jnd
            && surfacePressedGap >= PerceptualColor.jnd
            && hoverPressedGap >= PerceptualColor.jnd
        let promotedContrast = measured >= 7.0

        #expect(resolvedDarkFull)
        #expect(resolvedLightFull)
        #expect(washesComplete)
        #expect(hasChartSeries)
        #expect(jndSeparated)
        #expect(promotedContrast)
    }
}
