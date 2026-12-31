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
        let style = ProofingStyle()
        let color = SwiftUI.Color(style)
        let values = environment(proofing: isProofing)
        expect(PerceptualColor(resolved: color.resolveHDR(in: values)), is: shown)
        expect(PerceptualColor(resolved: color.resolvedHDR(in: values)), is: shown)
        expect(PerceptualColor(resolved: style.adjusted(.when(.light, .sequence([]))).resolvedHDR(in: values)), is: shown)
    }

    // --- [APPEARANCES]

    private static let appearances: [(scheme: ColorScheme, contrast: ColorSchemeContrast, names: [NSAppearance.Name])] = [
        (.light, .standard, [.aqua, .vibrantLight]), (.dark, .standard, [.darkAqua, .vibrantDark]), (.light, .increased, [.accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight]),
        (.dark, .increased, [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark])
    ]

    @Test(arguments: appearances) func onlyAppearancesOfBothRequestedTraitsMatch(scheme: ColorScheme, contrast: ColorSchemeContrast, names: [NSAppearance.Name]) {
        let matches = Self.appearances.flatMap(\.names).filter { NSAppearance.matches($0, scheme: scheme, contrast: contrast) }
        expectNoDifference(matches, names)
        #expect(!NSAppearance.matches(nil, scheme: scheme, contrast: contrast))
    }

    @Test(arguments: [NSAppearance.Name.aqua, .vibrantLight, .darkAqua, .vibrantDark], [ColorScheme.light, .dark]) func aViewKeepsItsDrawingAppearanceOnlyForTheSameTraits(
        drawing: NSAppearance.Name, scheme: ColorScheme
    ) throws {
        let source = try #require(NSAppearance(named: drawing))
        let standard: NSAppearance.Name = scheme == .dark ? .darkAqua : .aqua
        let increased: NSAppearance.Name = scheme == .dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua
        source.performAsCurrentDrawingAppearance {
            let sameScheme = (drawing == .darkAqua || drawing == .vibrantDark) == (scheme == .dark)
            expectNoDifference(NSAppearance.resolved(for: scheme, contrast: .standard)?.name, sameScheme ? drawing : standard)
            let replacement = NSAppearance.resolved(for: scheme, contrast: .increased)
            expectNoDifference(replacement?.bestMatch(from: [standard, increased]), replacement == nil ? nil : increased)
        }
    }

    @Test(arguments: [(.aqua, .light, true), (.vibrantDark, .dark, false), (.darkAqua, .light, false)] as [(NSAppearance.Name, ColorScheme, Bool)]) func onlyAnOpaqueAppearanceOfItsSchemeIsASample(
        name: NSAppearance.Name, scheme: ColorScheme, isCanonical: Bool
    ) throws { #expect(try #require(NSAppearance(named: name)).isCanonical(for: scheme, contrast: .standard) == isCanonical) }

    @Test(arguments: [(ColorScheme.dark, SIMD3(0.2, 0.9, 0.3)), (.light, SIMD3(0.9, 0.1, 0.2))]) func aDynamicColorRestoresBothDrawingScopes(scheme: ColorScheme, encoded: SIMD3<Double>) throws {
        let dynamic = NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantDark]) {
            case .vibrantDark: NSColor(srgbRed: 0.2, green: 0.9, blue: 0.3, alpha: 1)
            case .darkAqua: NSColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1)
            default: NSColor(srgbRed: 0.9, green: 0.1, blue: 0.2, alpha: 1)
            }
        }
        let pattern = NSColor(patternImage: NSImage(size: NSSize(width: 2, height: 2), flipped: false) { _ in true })
        let (vibrant, dark, aqua) = try (#require(NSAppearance(named: .vibrantDark)), #require(NSAppearance(named: .darkAqua)), #require(NSAppearance(named: .aqua)))
        let original = NSAppearance.currentDrawing()
        let expected = PerceptualColor(gamut: .sRGB, encoded: encoded)
        dark.performAsCurrentDrawingAppearance {
            vibrant.performAsCurrentDrawingAppearance {
                let direct = dynamic.resolvedPerceptualColor(in: scheme == .dark ? vibrant : aqua)
                #expect(direct.map { $0.deltaE(to: expected) < 1e-4 } == true)
                #expect(NSAppearance.currentDrawing() === vibrant)
                let wrapped = SwiftUI.Color(nsColor: dynamic).resolvedHDR(in: environment(scheme: scheme))
                #expect(PerceptualColor(resolved: wrapped).deltaE(to: expected) < 1e-4)
                #expect(NSAppearance.currentDrawing() === vibrant)
                #expect(pattern.resolvedPerceptualColor(in: dark) == nil)
                #expect(NSAppearance.currentDrawing() === vibrant)
            }
            #expect(NSAppearance.currentDrawing() === dark)
        }
        #expect(NSAppearance.currentDrawing() === original)
    }

    // --- [LIGHT]

    @Test func quartzDistinguishesUnknownHeadroomFromStandardRange() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let unknown = try #require(CGColor(headroom: 0, colorSpace: space, red: 1, green: 0, blue: 0, alpha: 0.5))
        let standard = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5)
        let color = try #require(PerceptualColor(cgColor: unknown))
        let tagged = try #require(PerceptualColor(cgColor: standard))
        #expect(unknown.contentHeadroom == 0)
        #expect(standard.contentHeadroom == 1)
        expect(color, is: SIMD4(1, 0, 0, 0.5))
        expect(tagged, is: SIMD4(1, 0, 0, 0.5))
        #expect(color.headroom == nil)
        #expect(tagged.headroom == 1)
    }

    @Test func lightOutsideSRGBKeepsItsHeadroomThroughSwiftUI() {
        let source = SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: 1.5, green: -0.2, blue: 0.3, opacity: 0.4), headroom: 2)
        let color = PerceptualColor(resolved: source)
        let samples = [source, color.resolved, color.swiftUIColor.resolvedHDR(in: environment())]
        let expected = SIMD4<Float>(1.5, -0.2, 0.3, 0.4)
        samples.forEach { sample in
            let actual = SIMD4(sample.linearRed, sample.linearGreen, sample.linearBlue, sample.opacity)
            #expect(actual.snapped(to: expected, within: 1e-5) == expected)
            #expect(sample.headroom == 2)
        }
        expect(color, is: expected)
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
        let (red, blue) = (light(1, 0, 0, headroom: headroom), light(0, 0, 1, alpha: 0, headroom: 4))
        let mixed = adjusted(red, .mix(with: blue, ratio: 0.5, in: .linear, premultiplied: isPremultiplied))
        let style = red.swiftUIColor.adjusted(.mix(with: blue.swiftUIColor, ratio: 0.5, in: .linear, premultiplied: isPremultiplied))
        [mixed, PerceptualColor(resolved: style.resolvedHDR(in: environment()))].forEach { sample in
            expect(sample, is: expected)
            expectNoDifference(sample.headroom, expectedHeadroom)
        }
    }

    @Test(arguments: [(0, 1, nil, nil), (0, 1, 1, 1), (1, 1, nil, 4), (0.5, 0, nil, 4)] as [(Double, Double, Double?, Double?)]) func transparentEndpointsKeepTheirOwnExposure(
        ratio: Double, alpha: Double, tag: Double?, expected: Double?
    ) {
        let mixed = adjusted(light(1, 0, 0, alpha: alpha, headroom: tag), .mix(with: light(0, 0, 1, alpha: 0, headroom: 4), ratio: ratio, in: .linear))
        expectNoDifference(mixed.headroom, expected)
        expectNoDifference(mixed.alpha, alpha * (1 - ratio))
    }

    @Test(arguments: [
        ([light(0, 0, 1), light(0, 0, 1)], SIMD4<Float>(0.0625, 0, 0.9375, 1)), ([light(0, 0, 1), light(0, 1, 0)], SIMD4(0.0625, 0.75, 0.1875, 1)),
        ([light(0, 1, 0), light(0, 0, 1)], SIMD4(0.0625, 0.1875, 0.75, 1))
    ]) func tintsApplyInTheOrderStated(grounds: [PerceptualColor], expected: SIMD4<Float>) {
        let tints = grounds.map { ColorAdjustment<PerceptualColor>.tint(over: $0, opacity: 0.25) }
        expect(adjusted(light(1, 0, 0, alpha: 0.5), .sequence(tints)), is: expected)
    }

    @Test func turningANeutralKeepsItNeutralAndAnInGamutBlueKeepsItsChroma() throws {
        let gray = light(0.25, 0.25, 0.25, alpha: 0.5, headroom: 2)
        let rotated = adjusted(gray, .oklch(chromaScale: 2, hueRotation: 125))
        expect(rotated, is: SIMD4(0.25, 0.25, 0.25, 0.5))
        expectNoDifference(rotated.headroom, 2)
        let blue = try #require(PerceptualColor(hex: "#0101ff"))
        #expect(adjusted(blue, .oklch()).deltaE(to: blue) < 1e-4)
    }

    @Test(arguments: [(ColorSchemeContrast.standard, Float(0.25)), (.increased, 0.75)]) func aTintIsStrongerUnderIncreasedContrast(contrast: ColorSchemeContrast, share: Float) {
        expect(adjusted(light(1, 0, 0, alpha: 0.5), .tint(over: light(0, 0, 1), opacity: 0.25, increasedContrast: 0.75), contrast: contrast), is: SIMD4(share, 0, 1 - share, 1))
    }

    @Test(arguments: [(ColorScheme.light, ColorSchemeContrast.standard, "paper"), (.light, .increased, "bright"), (.dark, .standard, "slate"), (.dark, .increased, "ink")])
    func onlyTheBranchTakenReadsItsSourcesAndABackingIsASupport(scheme: ColorScheme, contrast: ColorSchemeContrast, expected: String) {
        func visits(_ adjustment: ColorAdjustment<String>) -> [(source: String, use: ColorAdjustment<String>.Use)] {
            var seen: [(String, ColorAdjustment<String>.Use)] = []
            _ = adjustment.applied(to: .black, scheme: scheme, contrast: contrast) { source, use in
                seen.append((source, use))
                return .white
            }
            return seen
        }
        let pipeline = visits(
            .sequence([
                .when(.light, contrast: .standard, .mix(with: "paper", ratio: 0.5)), .when(.light, contrast: .increased, .mix(with: "bright", ratio: 0.5)),
                .when(.dark, contrast: .standard, .mix(with: "slate", ratio: 0.5)), .when(.dark, contrast: .increased, .mix(with: "ink", ratio: 0.5)),
                .contrast(.text, against: "panel", backing: "canvas")
            ]))
        expectNoDifference(pipeline.map(\.source), [expected, "panel", "canvas"])
        expectNoDifference(pipeline.map(\.use), [.paint, .paint, .support])
        let ground = ColorAdjustment<String>.contrast(.text, against: "panel")
        let lone = visits(ground)
        expectNoDifference(lone.map(\.source), ["panel"])
        expectNoDifference(lone.map(\.use), [.support])
        let repeated = visits(.when(scheme, contrast: contrast, .sequence([.mix(with: "panel", ratio: 0.5), ground])))
        expectNoDifference(repeated.map(\.source), ["panel", "panel"])
        expectNoDifference(repeated.map(\.use), [.paint, .support])
    }

    @Test(arguments: [(-1.0, 0.0), (2, 1), (.nan, 0)]) func aMixStopsAtTheEndpoints(ratio: Double, blue: Double) {
        let mixed = adjusted(light(1, 0, 0), .mix(with: light(0, 0, 1), ratio: ratio, in: .linear))
        expect(mixed, is: SIMD4(Float(1 - blue), 0, Float(blue), 1))
    }

    @Test func aNestedAdjustmentKeepsTheOrderAndMultiplicityOfItsOperations() {
        let red = light(1, 0, 0).swiftUIColor
        let mix = ColorAdjustment<SwiftUI.Color>.mix(with: light(0, 0, 1).swiftUIColor, ratio: 0.5, in: .linear)
        let tint = ColorAdjustment<SwiftUI.Color>.tint(over: light(0, 1, 0).swiftUIColor, opacity: 0.5)
        let nested = red.adjusted(.sequence([mix, .sequence([mix, tint])]))
        let separate = red.adjusted(mix).adjusted(mix).adjusted(tint)
        [nested, separate].forEach { color in expect(PerceptualColor(resolved: color.resolvedHDR(in: environment())), is: SIMD4(0.125, 0.5, 0.375, 1)) }
        expect(PerceptualColor(resolved: red.adjusted(.sequence([])).resolvedHDR(in: environment())), is: SIMD4(1, 0, 0, 1))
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
        let solved = ColorAdjustment<PerceptualColor>.when(.dark, .sequence([.contrast(Contrast(wcag21: 4.5), against: .black)])).applied(
            to: light(0.2, 0.2, 0.2), scheme: .dark, contrast: .standard, view: { color in viewing?.corresponding(color) ?? color }, resolving: { source, _ in source })
        expect(solved, is: SIMD4(level, level, level, 1))
    }
}
