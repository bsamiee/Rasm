internal import Color
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct TokensTests {
    @Test func typographyRolesAndJsonValidationEnforceKnownKeysAndFiniteScales() throws {
        let scale = try #require(Typography.Scale(rawValue: 1.15))
        let typography = Typography(faces: [.code: .custom(postScriptName: "Menlo-Regular")], scale: scale)
        let resolved = typography.font(for: .code)
        let encoded = try JSONEncoder().encode(typography)
        let decoded = try JSONDecoder().decode(Typography.self, from: encoded)
        let unknownKeyJSON = Data(#"{"scale":1.0,"extra":"invalid"}"#.utf8)
        let unknownFaceJSON = Data(#"{"unknown":{}}"#.utf8)
        let invalidScaleJSON = Data(#"{"scale":9.0}"#.utf8)
        let missingFontFallback = Typography(faces: [.body: .custom(postScriptName: "NonExistentFontXYZ-Regular")])

        expectNoDifference(decoded, typography)
        let resolvedDiffers = resolved != typography.font(for: .body)
        #expect(resolvedDiffers)
        expectNoDifference(missingFontFallback.font(for: .body), Font.system(.body))
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Typography.self, from: unknownKeyJSON) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Typography.Face.self, from: unknownFaceJSON) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Typography.self, from: invalidScaleJSON) }
    }

    @Test func customFontValidationPreservesFixedPitchRequirementAcrossRoles() {
        let typography = Typography(faces: [.body: .custom(postScriptName: "Helvetica"), .code: .custom(postScriptName: "Helvetica")])
        let customBody = Font.custom("Helvetica", size: 13, relativeTo: .body)
        let systemCode = Font.system(.body, design: .monospaced)

        expectNoDifference(typography.font(for: .body), customBody)
        expectNoDifference(typography.font(for: .code), systemCode)
        expectNoDifference(typography.font(for: .body), customBody)
    }

    @Test(arguments: [#"{"itemSpacing":-4}"#, #"{"density":"compact","bogus":12}"#, #"{"density":"tight"}"#]) func storedMetricsRefuseWhatNoThemeCanUse(json: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MetricsOverride.self, from: Data(json.utf8)) }
    }

    @Test(arguments: [(ColorSchemeContrast.standard, 0.5), (.increased, 1)]) func hairlineCoversOneDevicePixelAndTwoUnderIncreasedContrast(contrast: ColorSchemeContrast, width: CGFloat) {
        expectNoDifference(ControlMetrics().hairlineWidth(pixelLength: 0.5, contrast: contrast), width)
    }

    @MainActor @Test func aChangeOfTheThemeSolvesItsPaletteOnceHoweverOftenItsViewUpdates() {
        let changed = ChangedTheme()
        let revisions = (0..<3).map { _ in changed.applying({ $0.colors.accentSource = .fixed(AdaptiveColor(.orange)) }, to: .default).colors.resolved(for: .dark).revision }
        expectNoDifference(Set(revisions).count, 1)
    }

    @Test func aStoredDensityReplacesSpacingAndRadiiAheadOfStatedLengths() {
        var theme = Theme(spacing: .comfortable, radii: .comfortable)
        theme.apply(MetricsOverride(density: .compact, itemSpacing: 7, cornerRadius: 3))
        expectNoDifference(theme.spacing, SpacingScale(sm: 6, md: 8, lg: 12, xl: 16, xxl: 24, item: 7, section: 12, contentPadding: 8))
        expectNoDifference(theme.radii, CornerRadii(control: 3, card: 3, panel: 3, sheet: 14))
        #expect(!theme.surface.isConcentric)
    }

    @Test func paletteSolvesBothModesAndRetainsCustomSeeds() throws {
        let seeds = SolvedColorScheme.Seeds(
            dark: PerceptualColor(oklch: .init(lightness: 0.42, chroma: 0.01, hue: 260)), accent: PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.11, hue: 165)))
        let palette = try Palette(seeds: seeds)
        expectNoDifference(palette.standardScheme.configuration.seeds.accent, seeds.accent)
        expectNoDifference(palette.highContrastScheme.configuration.seeds.accent, seeds.accent)
        expectNoDifference(palette.highContrastScheme.configuration.contrast, .increased)
        expectNoDifference(palette.standardScheme.configuration.contrast, .standard)
    }

    @Test func paletteCoversAllNineteenRolesWithJndWashesAndPromotesForegroundContrast() {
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
        let washes = Set(Palette.Wash.allCases)
        let resolvedDarkFull = Set(resolvedDark.colors.keys) == roles
        let resolvedLightFull = Set(resolvedLightHigh.colors.keys) == roles
        let washesComplete = Set(resolvedDark.washes.keys) == washes
        let hasChartSeries = !resolvedDark.chartSeries.isEmpty
        let jndSeparated = surfaceHoverGap >= PerceptualColor.jnd && surfacePressedGap >= PerceptualColor.jnd && hoverPressedGap >= PerceptualColor.jnd
        let promotedContrast = measured.map { $0 >= 7.0 } == true

        #expect(resolvedDarkFull)
        #expect(resolvedLightFull)
        #expect(washesComplete)
        #expect(hasChartSeries)
        #expect(jndSeparated)
        #expect(promotedContrast)
    }
}
