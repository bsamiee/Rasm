@testable import Appearance
import SwiftUI
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ContrastSolverTests {
    @Test
    func defaultSolvedSchemePassesAllVerificationChecks() throws {
        let scheme = try SolvedColorScheme.derive().get()
        let findings = scheme.verify()
        let passed = findings.isEmpty

        #expect(passed)
    }

    @Test(arguments: [SchemeVariant.fidelity, .tonal, .vibrant])
    func chromaticVariantsVerifyDirectlyUnderStandardAndHighContrast(variant: SchemeVariant) throws {
        let standard = try SolvedColorScheme.derive(variant: variant, contrast: .standard).get()
        let high = try SolvedColorScheme.derive(variant: variant, contrast: .high).get()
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
        let solved = try SolvedColorScheme.solve(mode: mode, seeds: tightMonoSeeds, variant: .monochrome, contrast: contrast).get()
        let palette = Palette(standardScheme: solved, highContrastScheme: solved)
        let resolved = palette.resolved(for: mode == .light ? .light : .dark, contrast: contrast == .high ? .increased : .standard)
        let allAchromatic = Palette.Role.allCases.allSatisfy { role in resolved[role].oklch.chroma <= 5e-3 }
        let primaryWCAG = resolved[.primary].contrast(against: resolved[.canvas], algorithm: .wcag21)
        let primaryAPCA = abs(resolved[.primary].contrast(against: resolved[.canvas], algorithm: .apca))
        let passed = solved.verify().isEmpty && allAchromatic && primaryWCAG >= 7.0 && primaryAPCA >= 75.0

        #expect(passed)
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
        let solved = try SolvedColorScheme.solve(mode: .dark, seeds: cuspSeeds, variant: .vibrant, contrast: .standard, gamut: gamut).get()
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
        let solvedDark = try SolvedColorScheme.solve(mode: .dark, seeds: tightDarkSeeds, contrast: .standard, gamut: .displayP3).get()
        let solvedLight = try SolvedColorScheme.solve(mode: .light, seeds: tightLightSeeds, contrast: .standard, gamut: .displayP3).get()
        let darkPrimaryContrast = solvedDark.dark[.foreground].contrast(against: solvedDark.dark[.canvas], algorithm: .wcag21)
        let lightPrimaryContrast = solvedLight.light[.foreground].contrast(against: solvedLight.light[.canvas], algorithm: .wcag21)
        let darkValid = darkPrimaryContrast >= 7.0
        let lightValid = lightPrimaryContrast >= 7.0

        #expect(darkValid)
        #expect(lightValid)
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
        let roleCountCorrect = Palette.Role.allCases.count == 19
        let resolvedDarkFull = resolvedDark.colors.count == 19 && resolvedLightHigh.colors.count == 19
        let washesComplete = resolvedDark.washes.count == Palette.InteractionWash.allCases.count
        let hasChartSeries = !resolvedDark.chartSeries.isEmpty
        let jndSeparated =
            surfaceHoverGap >= PerceptualColor.jnd
            && surfacePressedGap >= PerceptualColor.jnd
            && hoverPressedGap >= PerceptualColor.jnd
        let promotedContrast = measured >= 7.0

        #expect(roleCountCorrect)
        #expect(resolvedDarkFull)
        #expect(washesComplete)
        #expect(hasChartSeries)
        #expect(jndSeparated)
        #expect(promotedContrast)
    }
}
