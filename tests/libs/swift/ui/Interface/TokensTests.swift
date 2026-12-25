internal import AppKit
internal import Color
internal import CoreText
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct TokensTests {
    @Test(arguments: [
        #"{"scale":1.0,"extra":"invalid"}"#, #"{"scale":0.849}"#, #"{"scale":3.001}"#, #"{"styles":{"body":{"face":{"unknown":{}}}}}"#, #"{"styles":{"body":{"face":{}}}}"#,
        #"{"styles":{"body":{"weight":450}}}"#, #"{"styles":{"body":{"size":12}}}"#
    ]) func storedTypographyRefusesWhatNoTextCanUse(json: String) { #expect(throws: DecodingError.self) { try JSONDecoder().decode(Typography.self, from: Data(json.utf8)) } }

    @Test(arguments: [0.85, 3]) func aScaleAtItsLimitReadsBack(scale: Double) throws {
        let limit = try #require(Typography.Scale(rawValue: scale))
        let typography = Typography(styles: [.code: .init(face: .custom(postScriptName: "Menlo-Regular"), weight: .bold, tracking: -0.02, lineHeight: .multiple(factor: 1.4))], scale: limit)
        expectNoDifference(try JSONDecoder().decode(Typography.self, from: JSONEncoder().encode(typography)), typography)
    }

    @Test func aFontThatIsNotInstalledFallsBackToTheSystems() {
        expectNoDifference(Typography(styles: [.body: .init(face: .custom(postScriptName: "NonExistentFontXYZ-Regular"))]).font(for: .body), Font.system(.body))
    }

    @Test func aStoredTypographyKeepsItsLimitsAndTakesTheRestFromItsParent() throws {
        let own = Typography(stackingScale: 1.6, largeControlScale: 1.3, minimumPointSize: 12)
        expectNoDifference(try JSONDecoder().decode(Typography.self, from: JSONEncoder().encode(own)), own)
        expectNoDifference(Typography(minimumPointSize: 14).merging(over: own), Typography(stackingScale: 1.6, largeControlScale: 1.3, minimumPointSize: 14))
    }

    @Test func aThemeCanChangeTheWeightOfARoleAndKeepTheRestOfItsParentsStyle() {
        let parent = Typography(styles: [.title: .init(face: .system, weight: .light, tracking: -0.02, lineHeight: .tight)])
        let merged = Typography(styles: [.title: .init(weight: .heavy)]).merging(over: parent)
        expectNoDifference(merged.styles, [.title: .init(face: .system, weight: .heavy, tracking: -0.02, lineHeight: .tight)])
        expectNoDifference(merged.font(for: .title), Font.system(.title).weight(.heavy))
    }

    @Test func customFontValidationPreservesFixedPitchRequirementAcrossRoles() {
        let typography = Typography(styles: [.body: .init(face: .custom(postScriptName: "Helvetica")), .code: .init(face: .custom(postScriptName: "Helvetica"))])
        let customBody = Font.custom("Helvetica", size: 13, relativeTo: .body)
        let systemCode = Font.system(.body, design: .monospaced)

        expectNoDifference(typography.font(for: .body), customBody)
        expectNoDifference(typography.font(for: .code), systemCode)
        expectNoDifference(typography.font(for: .body), customBody)
    }

    @Test(arguments: [#"{"itemSpacing":-4}"#, #"{"radii":{"card":-1}}"#, #"{"density":"compact","bogus":12}"#, #"{"density":"tight"}"#]) func storedMetricsRefuseWhatNoThemeCanUse(json: String) {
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

    @Test func aStoredDensityReplacesSpacingAndRadiiAheadOfStatedLengthsAndShadows() {
        var theme = Theme(spacing: .comfortable, radii: .comfortable)
        theme.apply(MetricsOverride(density: .compact, itemSpacing: 7, radii: [.control: 3], shadows: [.modal: []]))
        expectNoDifference(theme.spacing, SpacingScale(sm: 6, md: 8, lg: 12, xl: 16, xxl: 24, item: 7, section: 12, contentPadding: 8))
        expectNoDifference(theme.radii, CornerRadii(control: 3, card: 8, panel: 10, sheet: 14))
        expectNoDifference(theme.elevation.shadows, Elevation().shadows.merging([.modal: []]) { _, own in own })
    }

    @Test(arguments: [(0.85, .caption2, 10), (0.85, .title, 0.85 * 22), (2, .caption2, 20)] as [(Double, Typography.Role, CGFloat)]) func smallTextNeverShrinksBelowTheSmallestLegibleSize(
        scale: Double, role: Typography.Role, size: CGFloat
    ) throws {
        let chosen = try #require(Typography.Scale(rawValue: scale))
        let typography = Typography(scale: chosen)
        #expect(abs(typography.font(for: role).resolve(in: EnvironmentValues().fontResolutionContext).pointSize - size) < 0.5)
    }

    @Test(arguments: [(1.1, .regular, .regular), (1.2, .regular, .large), (2, .small, .small)] as [(Double, ControlSize, ControlSize)]) func controlsGrowWithLargeTextUnlessTheirSizeWasChosen(
        scale: Double, size: ControlSize, expected: ControlSize
    ) throws {
        let chosen = try #require(Typography.Scale(rawValue: scale))
        expectNoDifference(Typography(scale: chosen).controlSize(for: size), expected)
    }

    // --- [PALETTE]

    @Test(arguments: [ColorScheme.light, .dark], [SolvedColorScheme.Role.hover, .pressed]) func aFillUnderThePointerIsSeenOnEverySurface(scheme: ColorScheme, role: SolvedColorScheme.Role) {
        let colors = Palette.default.resolved(for: scheme)
        [SolvedColorScheme.Role.canvas, .surface, .panel].forEach { ground in #expect(colors[role].composited(over: colors[ground]).deltaE(to: colors[ground]) >= PerceptualColor.jnd) }
    }

    @Test(arguments: [ColorScheme.light, .dark], [SIMD3(1, 0.85, 0), SIMD3(0.05, 0.08, 0.35), .one, .zero]) func aLabelReadsOnAnyAccentWhateverThePointerDoes(
        scheme: ColorScheme, accent: SIMD3<Double>
    ) {
        var palette = Palette.default
        palette.accentSource = .fixed(AdaptiveColor(uniform: PerceptualColor(gamut: .sRGB, encoded: accent)))
        let colors = palette.resolved(for: scheme)
        let fills = [colors[.accent], colors[.accentHover], colors[.accentPressed]]
        #expect(colors[.accentForeground].meets(.text, against: fills))
        #expect(fills.dropFirst().allSatisfy { fill in fill.deltaE(to: fills[0]) >= PerceptualColor.jnd })
    }

    @Test(arguments: [ColorScheme.light, .dark], [SIMD3(1, 0.85, 0), SIMD3(0.05, 0.08, 0.35)]) func contentOnAFillIsSolvedForThatFill(scheme: ColorScheme, fill: SIMD3<Double>) {
        let ground = PerceptualColor(gamut: .sRGB, encoded: fill)
        let colors = Palette.default.grounded(on: ground).resolved(for: scheme)
        #expect(colors[.secondary].meets(.text, against: [ground]))
        #expect(colors[.accent].meets(.text, against: [ground]))
        #expect(colors[.controlBorder].meets(.ui, against: [ground]))
    }

    @Test func aPaletteStatesTheColorItDrewInPlaceOfAnUnreadableOneAndNothingForTheRest() throws {
        let pale = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.95, 0.95, 0.95))
        var palette = Palette.default
        palette.overrides = [.secondary: AdaptiveColor(uniform: pale), .primary: AdaptiveColor(uniform: .black)]
        let resolved = palette.resolved(for: .light)
        let adjustment = try #require(resolved.adjustments[.secondary])
        expectNoDifference(adjustment.authored, pale)
        expectNoDifference(adjustment.solution.color, resolved[.secondary])
        #expect(!pale.meets(adjustment.requirement, against: [resolved[.canvas]]))
        expectNoDifference(resolved.adjustments[.primary], nil)
    }

    @Test func aColorOfAnAppIsMadeReadableOnItsGroundAndStatesWhatItReplaced() throws {
        let label = ColorToken(name: "note.label", source: .hue(90), ground: .token(ColorToken(name: "note.paper", source: .hue(90, lightness: 0.9...0.9, chroma: 0.05), requirement: nil)))
        let pale = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.95, 0.95, 0.95))
        var palette = Palette.default
        let standard = palette.resolved(for: .dark)
        #expect(standard[label].meets(.text, against: [standard.ground(of: label)]))
        palette[label] = AdaptiveColor(uniform: pale)
        let changed = palette.resolved(for: .dark)
        expectNoDifference(changed.adjustment(of: label)?.authored, pale)
        #expect(changed[label].meets(.text, against: [changed.ground(of: label)]))
    }

    @Test func aStoredColorOfAnAppReadsBackByNameAndLeavesOtherAppearancesAlone() throws {
        let mark = ColorToken(name: "note.mark", source: .role(.success), requirement: nil)
        let ink = PerceptualColor(gamut: .sRGB, encoded: SIMD3(1, 0, 0))
        let document = ThemeDocument(name: "Paper", tokens: [.dark: [mark.name: ink]])
        let stored = try JSONDecoder().decode(ThemeDocument.self, from: document.encoded())
        let colors = try stored.resolve { _ in nil }.applying(to: .default).colors
        #expect(colors.resolved(for: .dark)[mark].deltaE(to: ink) < PerceptualColor.jnd)
        expectNoDifference(colors.resolved(for: .light)[mark], Palette.default.resolved(for: .light)[.success])
    }

    @Test(arguments: [ColorScheme.light, .dark]) func aSystemColorFollowsTheContrastChosenForAView(scheme: ColorScheme) {
        let color = AdaptiveColor(SwiftUI.Color(nsColor: .secondaryLabelColor))
        #expect(color.color(for: scheme) != color.color(for: scheme, contrast: .increased))
    }

    @Test(arguments: [ColorScheme.light, .dark]) func increasedContrastRaisesTheTextOfASchemeThatStatesNone(scheme: ColorScheme) throws {
        let palette = try Palette(seeds: SolvedColorScheme.Seeds(accent: PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.11, hue: 165))))
        let (standard, increased) = (palette.resolved(for: scheme), palette.resolved(for: scheme, contrast: .increased))
        #expect(increased[.muted].meets(.body, against: [increased[.canvas]]))
        #expect(increased[.muted].margin(.body, against: [increased[.canvas]]) > standard[.muted].margin(.body, against: [standard[.canvas]]))
    }

    @MainActor @Test(arguments: [(.all, true), ([.top, .horizontal], false)] as [(Edge.Set, Bool)]) func aSurfaceCastsNoShadowOverTheEdgeAnotherStandsAt(edges: Edge.Set, reachesBelow: Bool) throws {
        let piece = Color.clear.frame(width: 80, height: 80).surface(.opaque(), in: Rectangle(), elevation: .overlay).environment(\.surfaceShadowEdges, edges)
        let drawn = try Offscreen(scale: 1).raster(of: piece, size: CGSize(width: 160, height: 160))
        #expect((drawn[80, 130].w > 4) == reachesBelow)
        #expect(drawn[30, 80].w > 4)
    }
}
