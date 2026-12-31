internal import AppKit
internal import Color
internal import ColorUI
internal import CoreText
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var tokenProofing = false }

private struct TokenProofingStyle: ShapeStyle, Hashable {
    func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: environment.tokenProofing ? 0 : 1, green: 0, blue: environment.tokenProofing ? 1 : 0, opacity: 1), headroom: nil)
    }
}

private func textScale(_ value: Double) throws -> Typography.Scale { try #require(Typography.Scale(rawValue: value)) }

private func configuredScheme(_ edit: (inout SolvedColorScheme.Configuration) -> Void) throws -> SolvedColorScheme {
    var configuration = SolvedColorScheme.Configuration()
    edit(&configuration)
    return try SolvedColorScheme(configuration)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TokensTests {
    private static let black = AdaptiveColor(uniform: .black)
    private static let white = AdaptiveColor(uniform: .white)

    // --- [TYPOGRAPHY]

    @Test(arguments: [
        #"{"scale":1.0,"extra":"invalid"}"#, #"{"scale":0.849}"#, #"{"scale":3.001}"#, #"{"styles":{"body":{"face":{"unknown":{}}}}}"#, #"{"styles":{"body":{"face":{}}}}"#,
        #"{"styles":{"body":{"weight":450}}}"#, #"{"styles":{"body":{"size":12}}}"#
    ]) func storedTypographyRefusesWhatNoTextCanUse(json: String) { #expect(throws: DecodingError.self) { try JSONDecoder().decode(Typography.self, from: Data(json.utf8)) } }

    @Test(arguments: [0.85, 3]) func aScaleAtItsLimitReadsBack(scale: Double) throws {
        let typography = Typography(
            styles: [.code: .init(face: .custom(postScriptName: "ExampleMono"), weight: .bold, tracking: -0.02, lineHeight: .multiple(factor: 1.4))], scale: try textScale(scale), stackingScale: 1.6,
            largeControlScale: 1.3, minimumPointSize: 12)
        expectNoDifference(try JSONDecoder().decode(Typography.self, from: JSONEncoder().encode(typography)), typography)
    }

    @Test func aStyleTakesFromItsParentWhatItLeavesOpen() {
        let parent = Typography(styles: [.title: .init(face: .system, weight: .light, tracking: -0.02, lineHeight: .tight)], stackingScale: 1.6, largeControlScale: 1.3, minimumPointSize: 12)
        let merged = Typography(styles: [.title: .init(weight: .heavy)], minimumPointSize: 14).merging(over: parent)
        expectNoDifference(merged.styles, [.title: .init(face: .system, weight: .heavy, tracking: -0.02, lineHeight: .tight)])
        expectNoDifference(merged, Typography(styles: merged.styles, stackingScale: 1.6, largeControlScale: 1.3, minimumPointSize: 14))
        expectNoDifference(merged.font(for: .title), Font.system(.title).weight(.heavy))
    }

    @MainActor @Test func aMissingFaceFallsBackAndAProportionalFaceStaysOutOfCode() throws {
        let face = try #require(NSFontManager.shared.availableFonts.first { name in NSFont(name: name, size: 13)?.isFixedPitch == false })
        let stated = Typography(styles: [.body: .init(face: .custom(postScriptName: face)), .code: .init(face: .custom(postScriptName: face))])
        expectNoDifference(stated.font(for: .body), .custom(face, size: 13, relativeTo: .body))
        expectNoDifference(stated.font(for: .code), .system(.body, design: .monospaced))
        let missing = Typography(styles: [.body: .init(face: .custom(postScriptName: "NonExistentFontXYZ-Regular"))])
        expectNoDifference(missing.font(for: .body), .system(.body))
    }

    @Test(arguments: [(0.85, .caption2, 10), (0.85, .title, 0.85 * 22), (2, .caption2, 20)] as [(Double, Typography.Role, CGFloat)]) func smallTextNeverShrinksBelowTheSmallestLegibleSize(
        scale: Double, role: Typography.Role, size: CGFloat
    ) throws {
        let typography = Typography(scale: try textScale(scale))
        #expect(abs(typography.font(for: role).resolve(in: EnvironmentValues().fontResolutionContext).pointSize - size) < 0.5)
    }

    @Test(arguments: [(1.1, .regular, .regular), (1.2, .regular, .large), (2, .small, .small)] as [(Double, ControlSize, ControlSize)]) func controlsGrowWithLargeTextUnlessTheirSizeWasChosen(
        scale: Double, size: ControlSize, expected: ControlSize
    ) throws { expectNoDifference(Typography(scale: try textScale(scale)).controlSize(for: size), expected) }

    // --- [METRICS]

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
        expectNoDifference(Theme.default.spacing, .compact)
        expectNoDifference(Theme.default.radii, .compact)
        var theme = Theme(spacing: .comfortable, radii: .comfortable)
        theme.apply(MetricsOverride(density: .compact, itemSpacing: 7, radii: [.control: 3], shadows: [.modal: []]))
        expectNoDifference(theme.spacing, SpacingScale(sm: 6, md: 8, lg: 12, xl: 16, xxl: 24, item: 7, section: 12, contentPadding: 8))
        expectNoDifference(theme.radii, CornerRadii(control: 3, card: 8, panel: 10, sheet: 14))
        expectNoDifference(theme.elevation.shadows, Elevation().shadows.merging([.modal: []]) { _, own in own })
    }

    // --- [PALETTE]

    @Test(arguments: [ColorScheme.light, .dark], [(SolvedColorScheme.Role.hover, 2.0), (.pressed, 4.0)]) func aFillUnderThePointerIsSeenOnEverySurface(
        scheme: ColorScheme, wash: (role: SolvedColorScheme.Role, steps: Double)
    ) {
        let colors = Palette.default.resolved(for: scheme)
        ([.canvas, .surface, .panel, .overlay, .raisedSurface] as [SolvedColorScheme.Role]).forEach { ground in
            let visible = ground == .canvas ? colors.visibleCanvas : colors[ground].composited(over: colors.visibleCanvas)
            #expect(colors.viewing.distance(from: visible, to: colors[wash.role].composited(over: visible)) >= wash.steps * PerceptualColor.jnd)
        }
    }

    // --- [GROUNDS]

    @Test func aTranslucentCanvasIsPaintedOnceUnderEveryTokenThatStandsOnIt() throws {
        var palette = try Self.translucent()
        let code = ColorToken(name: "test.code", source: .role(.canvas), requirement: nil)
        let (onCanvas, onCode) = (ColorToken(name: "test.onCanvas", source: .role(.primary), ground: .role(.canvas)), ColorToken(name: "test.onCode", source: .role(.primary), ground: .token(code)))
        let resolved = palette.resolved(for: .dark)
        expectNoDifference(resolved.visibleCanvas.alpha, 1)
        expectNoDifference([resolved.visibleCanvas, resolved.ground(of: onCanvas), resolved.ground(of: onCode)].map(Self.level), [0.5, 0.5, 0.5])
        palette[code] = Self.halfWhite
        expectNoDifference(Self.level(palette.resolved(for: .dark).ground(of: onCode)), 0.75)
    }

    @Test func aMixKeepsTheOpacityOfItsPaint() throws {
        let mix = ColorToken(name: "test.mix", source: .adjusted(.role(.canvas), .mix(with: .fixed(Self.black), ratio: 0.5, in: .linear, premultiplied: true)), requirement: nil)
        let mixed = try Self.translucent().resolved(for: .dark)[mix]
        expectNoDifference([Self.level(mixed), mixed.alpha], [0.3333, 0.75])
    }

    @Test func aColorOfAnotherPaletteIsALayerOfItsOwn() throws {
        let (palette, other) = (try Self.translucent(), try Self.translucent())
        let ink = AdaptiveColor(uniform: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.5)))
        let styles = [palette.canvas, other.canvas, Self.halfWhite].map { ground in palette.foreground(ink, on: ground, requirement: .text) }
        #expect(styles[0] != styles[1])
        let shown = ResolvedAppearance(colorScheme: .dark).environmentValues
        let inks = styles.map { style in PerceptualColor(resolved: style.resolve(in: shown)) }
        #expect(inks[0] != inks[1])
        #expect(inks[1].deltaE(to: inks[2]) < 1e-4)
    }

    @Test func aPanelTheSystemColorsMovesAwayFromFixedGroundsAndAStatedOneStays() throws {
        let gray = PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.6))
        let scheme = try configuredScheme { configuration in (configuration.seeds.light, configuration.policy.separation[.panel]) = (.white, 3) }
        var palette = Palette(.init(standardScheme: scheme, usesNativeColors: true))
        palette.systemColors = SystemColors([.light: [.canvas: .white, .primary: .black, .panel: gray]])
        palette[.raisedSurface] = AdaptiveColor(uniform: gray)
        let moved = palette.resolved(for: .light)
        expectNoDifference(moved[.raisedSurface], gray)
        let visible = [SolvedColorScheme.Role.raisedSurface, .panel].map { role in moved[role].composited(over: moved.visibleCanvas) }
        #expect(moved.viewing.distance(from: visible[0], to: visible[1]) + 1e-9 >= 3 * scheme.configuration.distinction)
        palette[.panel] = AdaptiveColor(uniform: gray)
        expectNoDifference(palette.resolved(for: .light)[.panel], gray)
    }

    private static let halfWhite = AdaptiveColor(uniform: PerceptualColor(gamut: .sRGB, linear: .one, alpha: 0.5))

    private static func translucent() throws -> Palette { Palette(.init(standardScheme: try configuredScheme { configuration in configuration.seeds.dark = .black }, overrides: [.canvas: halfWhite])) }
    private static func level(_ color: PerceptualColor) -> Double { (color.linear(.sRGB).x * 1e4).rounded() / 1e4 }

    // --- [WASHES]

    @Test func aHoverWithoutASeparationStaysClearUntilItIsStated() throws {
        var palette = Palette(.init(standardScheme: try configuredScheme { configuration in configuration.policy.separation.removeValue(forKey: .hover) }))
        expectNoDifference(palette.resolved(for: .light)[.hover].alpha, 0)
        palette[.panel] = AdaptiveColor(uniform: palette.resolved(for: .light)[.panel])
        expectNoDifference(palette.resolved(for: .light)[.hover].alpha, 0)
        let stated = PerceptualColor(gamut: .sRGB, linear: SIMD3(0.2, 0.4, 0.8), alpha: 0.3)
        palette[.hover] = AdaptiveColor(uniform: stated)
        expectNoDifference(palette.resolved(for: .light)[.hover], stated)
    }

    @Test(arguments: [SolvedColorScheme.Role.hover, .shadow]) func aWashFollowsTheAccentItIsInkedWith(role: SolvedColorScheme.Role) throws {
        var palette = Palette(.init(standardScheme: try configuredScheme { configuration in configuration.policy.inks.merge([.hover: .borderAccent, .shadow: .accent]) { _, followed in followed } }))
        func strays(from color: PerceptualColor) -> Bool { palette.resolved(for: .light)[role].withAlpha(1).deltaE(to: color) >= PerceptualColor.jnd }
        let accents = [SIMD3(1.0, 0, 0), SIMD3(0, 0, 1)].map { encoded in PerceptualColor(gamut: .sRGB, encoded: encoded) }
        let missed = accents.filter { accent in
            palette.scopedAccent = AdaptiveColor(uniform: accent)
            return strays(from: accent)
        }
        expectNoDifference(missed, [])
        let green = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0, 1, 0))
        palette[role == .hover ? .borderAccent : .shadow] = AdaptiveColor(uniform: green)
        #expect(!strays(from: green))
    }

    @Test func aShadowIsBlackUntilItIsInkedWithSomethingElse() { #expect(Palette.default.resolved(for: .light)[Elevation.Shadow().role].withAlpha(1).deltaE(to: .black) < PerceptualColor.jnd) }

    @Test(arguments: [(true, true, false), (true, false, true), (false, true, true)]) func aLabelMustReadOnEveryStateOfItsFill(isRequired: Bool, hasWhiteHover: Bool, isMet: Bool) throws {
        let scheme = try configuredScheme { configuration in configuration.policy.contrast[.accentForeground] = isRequired ? configuration.policy.contrast[.accentForeground] : nil }
        var palette = Palette(.init(standardScheme: scheme))
        (palette[.accent], palette[.accentPressed], palette[.accentForeground]) = (Self.black, Self.black, Self.white)
        palette[.accentHover] = hasWhiteHover ? Self.white : Self.black
        let resolved = palette.resolved(for: .light)
        expectNoDifference(resolved[.accentForeground], .white)
        expectNoDifference(resolved.adjustments[.accentForeground]?.solution.isMet, isMet ? nil : false)
    }

    // --- [CHARTS]

    @Test(arguments: [([1, 2, 3], [3, 1, 2]), ([2], [2, 2, 2]), ([], [])] as [([Int], [Int])]) func aChartKeepsItsSeriesColorsAndFillsTheRestFromThoseUnused(active: [Int], expected: [Int]) {
        let colors = [SIMD3(1.0, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 1, 0)].map { encoded in PerceptualColor(gamut: .sRGB, encoded: encoded) }
        func keyed(_ keys: [Int]) -> OrderedDictionary<Int, PerceptualColor> { OrderedDictionary(uniqueKeysWithValues: keys.map { key in (key, colors[key]) }) }
        expectNoDifference(Palette.chartColors(standard: keyed([0, 1, 2]), active: keyed(active)), expected.map { key in colors[key] })
    }

    @Test func aChartStatedEmptyHasNoColors() {
        var palette = Palette.default
        palette.chartOverride = []
        expectNoDifference(palette.resolved(for: .light).chartSeries, [])
    }

    @Test func aSeriesKeepsItsToneUnderIncreasedContrast() throws {
        let levels = [Contrast(wcag21: 7), Contrast(wcag21: 4.5), Contrast(wcag21: 3)]
        let standard = try configuredScheme { configuration in
            configuration.variant = .monochrome
            (configuration.policy.chartHueTurn, configuration.policy.promotion, configuration.policy.chartSeparation) = (0, [], 0.01)
            (configuration.policy.chartContrast, configuration.policy.chartCandidateLimit) = (levels, 3)
        }
        let increased = try configuredScheme { configuration in
            configuration = standard.configuration
            configuration.contrast = .increased
            (configuration.policy.chartContrast, configuration.policy.chartCandidateLimit) = ([levels[0], Contrast(wcag21: 7, apca: 0), levels[2], levels[1]], 4)
        }
        let series = Palette(.init(standardScheme: standard, highContrastScheme: increased)).resolved(for: .light, contrast: .increased).chartSeries
        expectNoDifference(Array(increased.light.chart.keys), [0, 2, 3])
        expectNoDifference(series, [0, 3, 2].compactMap { key in increased.light.chart[key] })
    }

    // --- [ENVIRONMENT]

    @MainActor @Test func aColorEditorReadsItsStyleInTheSuppliedEnvironmentWithoutOverwritingIt() throws {
        let style = SwiftUI.Color(TokenProofingStyle())
        let selection = Binding(storing: style)
        var session: EditSession<SwiftUI.Color>?
        let mounted = Offscreen().host(EditedProbe(Edited(selection)) { session = $0 }, size: CGSize(width: 10, height: 10))
        defer { withExtendedLifetime(mounted) {} }
        let source = try #require(session)
        let ordinary = ResolvedAppearance(colorScheme: .light).environmentValues
        var proof = ordinary
        proof.tokenProofing = true
        let paints = [ordinary, proof, ordinary].map { environment in source.perceptual(in: environment).value }
        let red = PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0))
        let blue = PerceptualColor(gamut: .sRGB, linear: SIMD3(0, 0, 1))
        expectNoDifference(paints, [red, blue, red])
        let preview = source.perceptual(in: proof).begin()
        preview.set(.black)
        expectNoDifference(preview.value, .black)
        preview.end(reverting: true)
        expectNoDifference(selection.wrappedValue, style)
    }

    @Test(arguments: [(ColorSchemeContrast.standard, CGFloat(2), Float(1), Float(0.5)), (.increased, 4, 1.75, 0.5)]) func anEffectReadsTheThemeOfItsView(
        contrast: ColorSchemeContrast, displayScale: CGFloat, contrastScale: Float, hairline: Float
    ) {
        var theme = Theme.default
        theme.radii.panel = 14
        let shown = ResolvedAppearance(colorScheme: .dark, contrast: contrast, displayScale: displayScale).environmentValues
        let uniforms = theme.uniforms(in: shown, increasedContrastScale: 1.75)
        let palette = theme.colors.resolved(in: shown)
        expectNoDifference(SolvedColorScheme.Role.allCases.filter { role in uniforms.colors[role] != palette[role] }, [])
        expectNoDifference([uniforms.cornerRadius, uniforms.contrastScale, uniforms.pixelScale, uniforms.hairlineWidth], [14, contrastScale, Float(displayScale), hairline])
    }

    @Test func aTokenStandsOnTheGroundItsEnvironmentDraws() {
        let token = ColorToken(name: "proofing.token", source: .fixed(Self.white), ground: .fixed(AdaptiveColor(SwiftUI.Color(TokenProofingStyle()))), requirement: Contrast(wcag21: 4.5))
        let off = ResolvedAppearance(colorScheme: .dark).environmentValues
        var on = off
        on.tokenProofing = true
        let palette = Palette.default.resolved(in: off)
        let grounds = [off, on].map { shown in palette.ground(of: token, in: shown).linearRGBA(.sRGB) }
        #expect(grounds.map { ground in ground.snapped(to: ground.rounded(.toNearestOrEven), within: 0.01) } == [SIMD4(1, 0, 0, 1), SIMD4(0, 0, 1, 1)])
        let drawn = [off, on].map { shown in palette.drawn(token, in: shown) }
        expectNoDifference(drawn.map { result in result.adjustment?.solution.isMet }, [true, true])
        #expect(drawn[0].color != drawn[1].color)
    }

    // --- [ACCENTS]

    @Test(arguments: [ColorScheme.light, .dark], [SIMD3(1, 0.85, 0), SIMD3(0.05, 0.08, 0.35), .one, .zero]) func aLabelReadsOnAnyAccentWhateverThePointerDoes(
        scheme: ColorScheme, accent: SIMD3<Double>
    ) {
        var palette = Palette.default
        palette.accentSource = .fixed(AdaptiveColor(uniform: PerceptualColor(gamut: .sRGB, encoded: accent)))
        let colors = palette.resolved(for: scheme)
        let fills = [colors[.accent], colors[.accentHover], colors[.accentPressed]]
        #expect(colors[.accentForeground].meets(.text, against: fills))
        #expect(fills.dropFirst().allSatisfy { $0.deltaE(to: fills[0]) >= PerceptualColor.jnd })
    }

    @Test(arguments: [ColorScheme.light, .dark], [SIMD3(1, 0.85, 0), SIMD3(0.05, 0.08, 0.35)]) func contentOnAFillIsSolvedForThatFill(scheme: ColorScheme, fill: SIMD3<Double>) {
        let ground = PerceptualColor(gamut: .sRGB, encoded: fill)
        let colors = Palette.default.grounded(on: ground).resolved(for: scheme)
        #expect(colors[.secondary].meets(.text, against: [ground]))
        #expect(colors[.accent].meets(.text, against: [ground]))
        #expect(colors[.controlBorder].meets(.ui, against: [ground]))
    }

    // --- [REPLACEMENTS]

    @Test func aStatedInkThatCannotBeReadIsReportedWithTheOneDrawn() throws {
        var palette = Palette.default
        palette.overrides = [.secondary: AdaptiveColor(uniform: Self.pale), .primary: Self.black]
        let resolved = palette.resolved(for: .light)
        let adjustment = try #require(resolved.adjustments[.secondary])
        expectNoDifference([adjustment.authored, adjustment.solution.color], [Self.pale, resolved[.secondary]])
        #expect(!Self.pale.meets(adjustment.requirement, against: [resolved[.canvas]]))
        #expect(resolved[.secondary].meets(adjustment.requirement, against: [resolved[.canvas]]))
        expectNoDifference(resolved.adjustments[.primary], nil)
    }

    @Test func aTokenOfAnAppReadsOnItsOwnGroundEvenWhenItIsReplaced() {
        let paper = ColorToken(name: "note.paper", source: .hue(90, lightness: 0.9...0.9, chroma: 0.05), requirement: nil)
        let label = ColorToken(name: "note.label", source: .hue(90), ground: .token(paper))
        var palette = Palette.default
        let designed = palette.resolved(for: .dark)
        #expect(designed[label].meets(.text, against: [designed.ground(of: label)]))
        let translucent = Self.pale.withAlpha(0.25)
        palette[label] = AdaptiveColor(uniform: translucent)
        let replaced = palette.resolved(for: .dark)
        expectNoDifference(replaced.adjustment(of: label)?.authored, translucent)
        #expect(replaced[label].meets(.text, against: [replaced.ground(of: label)]))
    }

    @Test func aStoredThemeReplacesATokenInItsOwnSchemeAlone() throws {
        let mark = ColorToken(name: "note.mark", source: .role(.success), requirement: nil)
        let ink = PerceptualColor(gamut: .sRGB, encoded: SIMD3(1, 0, 0))
        let stored = try JSONDecoder().decode(ThemeDocument.self, from: ThemeDocument(name: "Paper", tokens: [.dark: [mark.name: ink]]).encoded())
        let colors = try stored.resolve { _ in nil }.applying(to: .default).colors
        #expect(colors.resolved(for: .dark)[mark].deltaE(to: ink) < PerceptualColor.jnd)
        expectNoDifference(colors.resolved(for: .light)[mark], Palette.default.resolved(for: .light)[.success])
    }

    private static let pale = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.95, 0.95, 0.95))

    // --- [CONTRAST]

    @Test(arguments: [ColorScheme.light, .dark], [ColorSchemeContrast.standard, .increased]) func aSystemColorFollowsTheAppearanceItCanActuallySample(
        scheme: ColorScheme, contrast: ColorSchemeContrast
    ) {
        let source = NSColor.secondaryLabelColor
        let color = SwiftUI.Color(nsColor: source)
        let values = ResolvedAppearance(colorScheme: scheme, contrast: contrast).environmentValues
        var direct: PerceptualColor?
        NSAppearance.resolved(for: scheme, contrast: contrast)?.performAsCurrentDrawingAppearance { direct = PerceptualColor(cgColor: source.cgColor) }
        let expected = direct?.resolved ?? color.resolveHDR(in: values)
        expectNoDifference(AdaptiveColor(color).color(for: scheme, contrast: contrast), PerceptualColor(resolved: expected))
    }

    @Test func aVibrantSampleLeavesTheCanonicalCanvasAvailableForReuse() throws {
        let colors = SystemColors()
        let values = ResolvedAppearance(colorScheme: .dark).environmentValues
        let (standard, vibrant) = try (#require(NSAppearance(named: .darkAqua)), #require(NSAppearance(named: .vibrantDark)))
        var samples: [SystemColors.Sample] = []
        var expected: [PerceptualColor?] = []
        [standard, vibrant, standard].forEach { appearance in
            appearance.performAsCurrentDrawingAppearance {
                samples.append(colors.sample(in: values))
                expected.append(PerceptualColor(cgColor: NSColor.textBackgroundColor.cgColor))
            }
        }
        expectNoDifference(samples.map(\.isReusable), [true, false, true])
        expectNoDifference(samples.map { $0.colors[.canvas] }, expected)
        expectNoDifference(samples[0].colors, samples[2].colors)
    }

    @Test(arguments: [ColorScheme.light, .dark]) func aPaletteGrownFromOneAccentReadsBetterUnderIncreasedContrast(scheme: ColorScheme) throws {
        let palette = try Palette(seeds: SolvedColorScheme.Seeds(accent: PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.11, hue: 165))))
        let (standard, increased) = (palette.resolved(for: scheme), palette.resolved(for: scheme, contrast: .increased))
        #expect(increased[.muted].meets(.body, against: [increased[.canvas]]))
        #expect(increased[.muted].margin(.body, against: [increased[.canvas]]) > standard[.muted].margin(.body, against: [standard[.canvas]]))
    }

    // --- [SHADOWS]

    @MainActor @Test(arguments: [(.all, true), ([.top, .horizontal], false)] as [(Edge.Set, Bool)]) func aSurfaceCastsNoShadowOverTheEdgeAnotherStandsAt(edges: Edge.Set, reachesBelow: Bool) throws {
        let piece = Color.clear.frame(width: 80, height: 80).surface(.opaque(), in: Rectangle(), elevation: .overlay).environment(\.surfaceShadowEdges, edges)
        let drawn = try Offscreen(scale: 1).raster(of: piece, size: CGSize(width: 160, height: 160))
        #expect((drawn[80, 130].w > 4) == reachesBelow)
        #expect(drawn[30, 80].w > 4)
    }
}
