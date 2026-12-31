internal import AppKit
internal import Color
internal import CustomDump
internal import Fixtures
internal import SwiftUI
internal import Testing

@testable internal import ColorUI

// --- [FIXTURES] ------------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var proofing = false }

private struct ProofingStyle: ShapeStyle, Hashable {
    func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: environment.proofing ? 0 : 1, green: 0, blue: environment.proofing ? 1 : 0, opacity: 1), headroom: nil)
    }
}

private func environment(scheme: ColorScheme = .light, contrast: ColorSchemeContrast = .standard, proofing: Bool = false) -> EnvironmentValues {
    var values = EnvironmentValues()
    (values.colorScheme, values._colorSchemeContrast, values.proofing) = (scheme, contrast, proofing)
    return values
}

private func light(_ red: Double, _ green: Double, _ blue: Double, alpha: Double = 1, headroom: Double? = nil) -> PerceptualColor {
    PerceptualColor(gamut: .sRGB, linear: SIMD3(red, green, blue), alpha: alpha, headroom: headroom)
}

private func expect(_ color: PerceptualColor, is want: SIMD4<Float>, at location: SourceLocation = #Testing::sourceLocation) {
    #expect(color.linearRGBA(.sRGB).snapped(to: want, within: 1e-4) == want, sourceLocation: location)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorResolutionTests {

    // --- [ENVIRONMENT]

    @Test(arguments: [ColorScheme.light, .dark], [ColorSchemeContrast.standard, .increased]) func aSemanticColorIsTheOneSwiftUIDraws(scheme: ColorScheme, contrast: ColorSchemeContrast) {
        let shown = environment(scheme: scheme, contrast: contrast)
        let colors: [SwiftUI.Color] = [.red, .yellow, .secondary, .accentColor]
        expectNoDifference(colors.map { color in color.resolvedHDR(in: shown) }, colors.map { color in color.resolveHDR(in: shown) })
    }

    @Test(arguments: [(false, SIMD4(1, 0, 0, 1)), (true, SIMD4(0, 0, 1, 1))] as [(Bool, SIMD4<Float>)]) func aColorFollowsTheEnvironmentKeyItsStyleReadsThroughAnAdjustment(
        isProofing: Bool, shown: SIMD4<Float>
    ) {
        let color = SwiftUI.Color(ProofingStyle())
        let values = environment(proofing: isProofing)
        expect(PerceptualColor(resolved: color.resolvedHDR(in: values)), is: shown)
        expect(PerceptualColor(resolved: color.adjusted(.when(.light, .sequence([]))).resolvedHDR(in: values)), is: shown)
    }

    // --- [APPEARANCES]

    @Test(arguments: [(.vibrantDark, .dark, .vibrantDark), (.vibrantDark, .light, .aqua), (.aqua, .dark, .darkAqua)] as [(NSAppearance.Name, ColorScheme, NSAppearance.Name)])
    func aViewKeepsTheAppearanceItDrawsInWhereTheSchemeAgrees(drawing: NSAppearance.Name, scheme: ColorScheme, expected: NSAppearance.Name) throws {
        var resolved: NSAppearance.Name?
        try #require(NSAppearance(named: drawing)).performAsCurrentDrawingAppearance { resolved = NSAppearance.resolved(for: scheme, contrast: .standard)?.name }
        expectNoDifference(resolved, expected)
    }

    @Test func plainAquaNeverStandsForIncreasedContrast() throws {
        var resolved: NSAppearance?
        try #require(NSAppearance(named: .aqua)).performAsCurrentDrawingAppearance { resolved = NSAppearance.resolved(for: .light, contrast: .increased) }
        #expect(resolved?.bestMatch(from: [.aqua, .accessibilityHighContrastAqua]) != .aqua)
    }

    @Test(arguments: [(.aqua, .light, true), (.vibrantDark, .dark, false), (.darkAqua, .light, false)] as [(NSAppearance.Name, ColorScheme, Bool)]) func onlyAnOpaqueAppearanceOfItsSchemeIsASample(
        name: NSAppearance.Name, scheme: ColorScheme, isCanonical: Bool
    ) throws { #expect(try #require(NSAppearance(named: name)).isCanonical(for: scheme, contrast: .standard) == isCanonical) }

    @Test func aDynamicColorIsReadInTheAppearanceAskedForAndLeavesTheOneDrawnIn() throws {
        let dynamic = NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantDark]) {
            case .vibrantDark: NSColor(srgbRed: 0.2, green: 0.9, blue: 0.3, alpha: 1)
            case .darkAqua: NSColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1)
            default: NSColor(srgbRed: 0.9, green: 0.1, blue: 0.2, alpha: 1)
            }
        }
        let pattern = NSColor(patternImage: NSImage(size: NSSize(width: 2, height: 2), flipped: false) { _ in true })
        let (vibrant, dark) = try (#require(NSAppearance(named: .vibrantDark)), #require(NSAppearance(named: .darkAqua)))
        var (read, unread, drawn): ([SwiftUI.Color.ResolvedHDR], PerceptualColor?, NSAppearance.Name?) = ([], .white, nil)
        vibrant.performAsCurrentDrawingAppearance {
            read = [ColorScheme.dark, .light].map { scheme in SwiftUI.Color(nsColor: dynamic).resolvedHDR(in: environment(scheme: scheme)) }
            unread = pattern.resolvedPerceptualColor(in: dark)
            drawn = NSAppearance.currentDrawing().name
        }
        let expected = [SIMD3(0.2, 0.9, 0.3), SIMD3(0.9, 0.1, 0.2)].map { encoded in PerceptualColor(gamut: .sRGB, encoded: encoded) }
        #expect(zip(read, expected).allSatisfy { resolved, color in PerceptualColor(resolved: resolved).deltaE(to: color) < 1e-4 }, "\(read)")
        expectNoDifference(unread, nil)
        expectNoDifference(drawn, vibrant.name)
    }

    // --- [LIGHT]

    @Test func lightOutsideSRGBKeepsItsHeadroomThroughSwiftUI() {
        let source = SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: 1.5, green: -0.2, blue: 0.3, opacity: 0.4), headroom: 2)
        let color = PerceptualColor(resolved: source)
        expect(color, is: SIMD4(1.5, -0.2, 0.3, 0.4))
        expectNoDifference([color.headroom, PerceptualColor(resolved: color.swiftUIColor.resolvedHDR(in: environment())).headroom], [2, 2])
    }

    @Test(arguments: [(1, 1), (nil, nil), (0.5, nil), (.infinity, nil), (.nan, nil)] as [(Float?, Double?)]) func headroomBelowOneOrWithoutANumberIsNone(stated: Float?, kept: Double?) {
        let base = SwiftUI.Color.Resolved(colorSpace: .sRGBLinear, red: 0.5, green: 0.4, blue: 0.3, opacity: 1)
        expectNoDifference(PerceptualColor(resolved: .init(base, headroom: stated)).headroom, kept)
    }

    @Test func aDisplayP3ColorReachesAppKitUnclipped() throws {
        let red = PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 0, 0), alpha: 0.6)
        let bridged = try #require(PerceptualColor(cgColor: red.nsColor.cgColor)).linearRGBA(.displayP3)
        #expect(bridged.snapped(to: SIMD4(1, 0, 0, 0.6), within: 1e-4) == SIMD4(1, 0, 0, 0.6))
    }
}

struct ColorAdjustmentTests {
    private func adjusted(_ color: PerceptualColor, _ adjustment: ColorAdjustment<PerceptualColor>, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        adjustment.applied(to: color, scheme: .light, contrast: contrast) { source, _ in source }
    }

    @Test(arguments: [(true, nil, SIMD4(1, 0, 0, 0.5), nil), (false, nil, SIMD4(0.5, 0, 0.5, 0.5), 4), (true, 2, SIMD4(1, 0, 0, 0.5), 2)] as [(Bool, Double?, SIMD4<Float>, Double?)])
    func aMixWeighsPremultipliedLightAndKeepsTheHeadroomItShows(isPremultiplied: Bool, headroom: Double?, expected: SIMD4<Float>, expectedHeadroom: Double?) {
        let mixed = adjusted(light(1, 0, 0, headroom: headroom), .mix(with: light(0, 0, 1, alpha: 0, headroom: 4), ratio: 0.5, in: .linear, premultiplied: isPremultiplied))
        expect(mixed, is: expected)
        expectNoDifference(mixed.headroom, expectedHeadroom)
    }

    @Test func tintsApplyInTheOrderStated() {
        let (blue, green) = (light(0, 0, 1), light(0, 1, 0))
        let red = light(1, 0, 0, alpha: 0.5)
        expect(adjusted(red, .sequence([.tint(over: blue, opacity: 0.25), .tint(over: green, opacity: 0.25)])), is: SIMD4(0.0625, 0.75, 0.1875, 1))
        expect(adjusted(red, .sequence([.tint(over: green, opacity: 0.25), .tint(over: blue, opacity: 0.25)])), is: SIMD4(0.0625, 0.1875, 0.75, 1))
    }

    @Test(arguments: [(ColorSchemeContrast.standard, Float(0.25)), (.increased, 0.75)]) func aTintIsStrongerUnderIncreasedContrast(contrast: ColorSchemeContrast, share: Float) {
        expect(adjusted(light(1, 0, 0, alpha: 0.5), .tint(over: light(0, 0, 1), opacity: 0.25, increasedContrast: 0.75), contrast: contrast), is: SIMD4(share, 0, 1 - share, 1))
    }

    @Test func onlyTheBranchTakenReadsItsSourcesAndABackingIsASupport() {
        var visits: [(source: String, use: ColorAdjustment<String>.Use)] = []
        let pipeline = ColorAdjustment<String>.sequence([
            .when(.light, .mix(with: "mix", ratio: 0.5, in: .linear)), .when(.dark, .mix(with: "skipped", ratio: 0.5, in: .linear)), .contrast(.text, against: "panel", backing: "canvas")
        ])
        _ = pipeline.applied(to: .black, scheme: .light, contrast: .standard) { source, use in
            visits.append((source, use))
            return .white
        }
        expectNoDifference(visits.map(\.source), ["mix", "panel", "canvas"])
        expectNoDifference(visits.map(\.use), [.paint, .paint, .support])
    }

    @Test func contrastIsSolvedOnTheGroundSeenOverItsBacking() {
        func solved(_ direction: Contrast.Direction) -> PerceptualColor {
            adjusted(light(0.5, 0.5, 0.5), .contrast(Contrast(wcag21: 4.5), against: light(0, 0, 0, alpha: 0.5), in: .displayP3, toward: direction, backing: .white))
        }
        let limit = Float(0.55 / 4.5 - 0.05)
        expect(solved(.darker), is: SIMD4(limit, limit, limit, 1))
        #expect(!solved(.lighter).meets(Contrast(wcag21: 4.5), against: [light(0.5, 0.5, 0.5)]))
    }

    @Test(arguments: [(nil, 0.2), (ViewingConditions(adapting: 16, background: 0.2, surround: 0.1, glare: 0.04), 0.28416)] as [(ViewingConditions?, Float)]) func contrastIsSolvedAsTheRoomShowsIt(
        viewing: ViewingConditions?, level: Float
    ) {
        let solved = ColorAdjustment<PerceptualColor>.contrast(Contrast(wcag21: 4.5), against: .black).applied(
            to: light(0.2, 0.2, 0.2), scheme: .dark, contrast: .standard, view: { color in viewing?.corresponding(color) ?? color }, resolving: { source, _ in source })
        expect(solved, is: SIMD4(level, level, level, 1))
    }
}
