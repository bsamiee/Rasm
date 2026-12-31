internal import Algorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import IdentifiedCollections
internal import Testing
internal import simd

@testable internal import Color

// --- [FIXTURES] ------------------------------------------------------------------------

private let samples: [SIMD3<Double>] = [.zero, .one, SIMD3(0.85, 0.25, 0.15), SIMD3(0.12, 0.68, 0.44), SIMD3(0.18, 0.36, 0.92)]

private let sharmaPairs: [(reference: SIMD3<Double>, sample: SIMD3<Double>, difference: Double)] = [
    (SIMD3(50, 2.6772, -79.7751), SIMD3(50, 0, -82.7485), 2.0425), (SIMD3(50, 3.1571, -77.2803), SIMD3(50, 0, -82.7485), 2.8615), (SIMD3(50, 2.8361, -74.02), SIMD3(50, 0, -82.7485), 3.4412),
    (SIMD3(50, -1.3802, -84.2814), SIMD3(50, 0, -82.7485), 1.0), (SIMD3(50, -1.1848, -84.8006), SIMD3(50, 0, -82.7485), 1.0), (SIMD3(50, -0.9009, -85.5211), SIMD3(50, 0, -82.7485), 1.0),
    (SIMD3(50, 0, 0), SIMD3(50, -1, 2), 2.3669), (SIMD3(50, -1, 2), SIMD3(50, 0, 0), 2.3669), (SIMD3(50, 2.49, -0.001), SIMD3(50, -2.49, 0.0009), 7.1792),
    (SIMD3(50, 2.49, -0.001), SIMD3(50, -2.49, 0.001), 7.1792), (SIMD3(50, 2.49, -0.001), SIMD3(50, -2.49, 0.0011), 7.2195), (SIMD3(50, 2.49, -0.001), SIMD3(50, -2.49, 0.0012), 7.2195),
    (SIMD3(50, -0.001, 2.49), SIMD3(50, 0.0009, -2.49), 4.8045), (SIMD3(50, -0.001, 2.49), SIMD3(50, 0.001, -2.49), 4.8045), (SIMD3(50, -0.001, 2.49), SIMD3(50, 0.0011, -2.49), 4.7461),
    (SIMD3(50, 2.5, 0), SIMD3(50, 0, -2.5), 4.3065), (SIMD3(50, 2.5, 0), SIMD3(73, 25, -18), 27.1492), (SIMD3(50, 2.5, 0), SIMD3(61, -5, 29), 22.8977), (SIMD3(50, 2.5, 0), SIMD3(56, -27, -3), 31.903),
    (SIMD3(50, 2.5, 0), SIMD3(58, 24, 15), 19.4535), (SIMD3(50, 2.5, 0), SIMD3(50, 3.1736, 0.5854), 1.0), (SIMD3(50, 2.5, 0), SIMD3(50, 3.2972, 0), 1.0),
    (SIMD3(50, 2.5, 0), SIMD3(50, 1.8634, 0.5757), 1.0), (SIMD3(50, 2.5, 0), SIMD3(50, 3.2592, 0.335), 1.0), (SIMD3(60.2574, -34.0099, 36.2677), SIMD3(60.4626, -34.1751, 39.4387), 1.2644),
    (SIMD3(63.0109, -31.0961, -5.8663), SIMD3(62.8187, -29.7946, -4.0864), 1.263), (SIMD3(61.2901, 3.7196, -5.3901), SIMD3(61.4292, 2.248, -4.962), 1.8731),
    (SIMD3(35.0831, -44.1164, 3.7933), SIMD3(35.0232, -40.0716, 1.5901), 1.8645), (SIMD3(22.7233, 20.0904, -46.694), SIMD3(23.0331, 14.973, -42.5619), 2.0373),
    (SIMD3(36.4612, 47.858, 18.3852), SIMD3(36.2715, 50.5065, 21.2231), 1.4146), (SIMD3(90.8027, -2.0831, 1.441), SIMD3(91.1528, -1.6435, 0.0447), 1.4441),
    (SIMD3(90.9257, -0.5406, -0.9208), SIMD3(88.6381, -0.8985, -0.7239), 1.5381), (SIMD3(6.7747, -0.2908, -2.4247), SIMD3(5.8714, -0.0985, -2.2286), 0.6377),
    (SIMD3(2.0776, 0.0795, -1.135), SIMD3(0.9033, -0.0636, -0.5514), 0.9082)
]

private func isClose(_ lhs: SIMD3<Double>, _ rhs: SIMD3<Double>, within tolerance: Double) -> Bool { distance(lhs, rhs) <= tolerance }

private func isClose(_ measured: Double?, _ expected: Double, within tolerance: Double) -> Bool { measured.map { value in abs(value - expected) <= tolerance } ?? false }

private func parsed(_ hex: String) throws -> PerceptualColor { try #require(PerceptualColor(hex: hex)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct PerceptualColorTests {
    @Test func brokenNumbersStillMakeAColorThatDraws() {
        let broken = PerceptualColor(xyz: SIMD3(.nan, 0.4, -.infinity), alpha: .nan, headroom: 0.5)
        expectNoDifference(broken, PerceptualColor(xyz: SIMD3(0, 0.4, 0)))
        expectNoDifference([-2, 1, 1e300].map { headroom in PerceptualColor(xyz: .one, headroom: headroom).headroom }, [nil, 1, nil])
    }

    // --- [GAMUTS]

    @Test(arguments: Gamut.allCases, samples) func coordinatesRoundTripThroughEveryGamutAndPolarForm(gamut: Gamut, sample: SIMD3<Double>) {
        let color = PerceptualColor(gamut: gamut, linear: sample, alpha: 0.75)
        #expect(isClose(color.linear(gamut), sample, within: 1e-9))
        #expect(isClose(gamut.decode(gamut.encode(sample)), sample, within: 1e-9))
        #expect(isClose(PerceptualColor(oklch: color.oklch).xyz, color.xyz, within: 1e-5))
        #expect(isClose(PerceptualColor(cieLab: color.cieLab).xyz, color.xyz, within: 1e-9))
    }

    @Test(arguments: [
        (Gamut.sRGB, SIMD3(0.03311848, 0.21404569, 0.60383205)), (.displayP3, SIMD3(-0.0076222, 0.22164765, 0.64571319)), (.rec2020, SIMD3(-0.10714697, 0.28182839, 0.6888291)),
        (.a98RGB, SIMD3(-0.04616923, 0.21774388, 0.62913187)), (.proPhoto, SIMD3(-0.30201875, 0.33917549, 0.73284287))
    ]) func encodedColorsConvertToLinearSRGBAsReferenceTransformsDo(gamut: Gamut, expected: SIMD3<Double>) {
        #expect(isClose(PerceptualColor(gamut: gamut, encoded: SIMD3(0.2, 0.5, 0.8)).linear(.sRGB), expected, within: 5e-4))
    }

    @Test(arguments: [(Gamut.sRGB, 0.02 / 12.92), (.displayP3, 0.02 / 12.92), (.rec2020, 0.02 / 4.5), (.a98RGB, 0.000183482), (.proPhoto, 0.02 / 16)]) func nearBlackFollowsTheStraightPartOfEachCurve(
        gamut: Gamut, linear: Double
    ) { #expect(isClose(gamut.decode(SIMD3(0.02, -0.02, 0)), SIMD3(linear, -linear, 0), within: 1e-8)) }

    @Test(arguments: [
        (Gamut.sRGB, 0.04045, 12.92, 0.055, 2.4), (.displayP3, 0.04045, 12.92, 0.055, 2.4), (.rec2020, 0.081242858298635, 4.5, 0.09929682680944, 1 / 0.45), (.proPhoto, 1.0 / 32, 16, 0, 1.8)
    ]) func transferUsesTheStraightSegmentThroughTheBreakpoint(gamut: Gamut, breakpoint: Double, slope: Double, offset: Double, gamma: Double) {
        let encoded = SIMD3(breakpoint / 2, breakpoint, breakpoint * 2)
        let linear = encoded / slope
        let decoded = SIMD3(linear.x, linear.y, pow((encoded.z + offset) / (1 + offset), gamma))
        let signal = SIMD3(encoded.x, encoded.y, (1 + offset) * pow(linear.z, 1 / gamma) - offset)
        #expect(isClose(gamut.decode(encoded), decoded, within: 1e-12))
        #expect(isClose(gamut.encode(linear), signal, within: 1e-12))
    }

    @Test(arguments: [
        (Gamut.sRGB, true, SIMD3(-0.151703719316242, 0, 0.151703719316242)), (.sRGB, false, SIMD3(-0.2584, 0, 0.151703719316242)), (.a98RGB, false, SIMD3(-0.02, 0, pow(0.02, 256.0 / 563)))
    ]) func negativeLightCanMirrorTheCurveOrContinueTheStraightSegment(gamut: Gamut, mirrored: Bool, expected: SIMD3<Double>) {
        let light = SIMD3(-0.02, 0, 0.02)
        #expect(isClose(gamut.encode(light, mirrored: mirrored), expected, within: 1e-12))
        #expect(isClose(gamut.decode(expected, mirrored: mirrored), light, within: 1e-12))
    }

    @Test(arguments: [
        (Gamut.sRGB, SIMD3(0.212639006, 0.715168679, 0.072192315), SIMD3(1.0, 0, 0)), (.displayP3, SIMD3(0.228974564, 0.691738522, 0.079286914), SIMD3(0.822461969, 0.033194199, 0.017082631)),
        (.rec2020, SIMD3(0.262700212, 0.677998072, 0.059301716), SIMD3(0.627403896, 0.069097289, 0.016391439)), (.a98RGB, SIMD3(0.297344975, 0.627363566, 0.075291458), SIMD3(0.715125607, 0, 0)),
        (.proPhoto, SIMD3(0.268318281, 0.715123191, 0.016558528), SIMD3(0.529280406, 0.098366222, 0.016875341))
    ]) func primariesWeighAndConvertAsTheReferenceImplementationDoes(gamut: Gamut, weights: SIMD3<Double>, red: SIMD3<Double>) {
        #expect(isClose(SIMD3<Double>(gamut.luminanceWeights), weights, within: 2e-5))
        #expect(isClose(Gamut.sRGB.convert(SIMD3(1, 0, 0), to: gamut), red, within: 2e-5))
    }

    @Test(arguments: [
        (PerceptualColor(gamut: .sRGB, linear: SIMD3(0, 1, 0)), Gamut?.some(.sRGB)), (PerceptualColor(gamut: .displayP3, linear: SIMD3(0, 1, 0)), .displayP3),
        (PerceptualColor(gamut: .rec2020, linear: SIMD3(0, 1, 0)), .rec2020), (PerceptualColor(gamut: .proPhoto, linear: SIMD3(0, 1, 0)), .proPhoto), (PerceptualColor(xyz: SIMD3(0, 1, 0)), nil)
    ]) func colorsNameTheFirstGamutThatHoldsThem(color: PerceptualColor, gamut: Gamut?) { expectNoDifference(color.gamut, gamut) }

    @Test(arguments: Gamut.allCases, [0.0, 29.2, 60, 109.8, 142.5, 195, 264, 328, 359.9]) func cuspIsTheMostSaturatedColorOfItsHue(gamut: Gamut, hue: Double) {
        let cusp = gamut.cusp(hue: hue)
        var beyond = cusp
        beyond.chroma += 0.01
        #expect(PerceptualColor(oklch: cusp).inGamut(gamut, tolerance: 1e-4))
        #expect(!PerceptualColor(oklch: beyond).inGamut(gamut, tolerance: 1e-5))
        #expect(abs(gamut.maximumChroma(lightness: cusp.lightness, hue: hue) - cusp.chroma) < 1e-4)
        #expect(stride(from: 0.02, to: 1, by: 0.02).allSatisfy { lightness in gamut.maximumChroma(lightness: lightness, hue: hue) <= cusp.chroma + 1e-3 })
        #expect(cusp.chroma <= gamut.maximumChroma + 1e-3)
    }

    @Test(arguments: [SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0), SIMD3(0, 1, 1), SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(0.25, 0, 0), SIMD3(0.75, 1, 0.75)] as [SIMD3<Double>])
    func mappingTakesTheMostSaturatedColorOfTheSameHueAndLightness(linear: SIMD3<Double>) {
        let color = PerceptualColor(gamut: .displayP3, linear: linear)
        let mapped = color.gamutMapped(to: .sRGB)
        var (same, richer) = (color.oklch, color.oklch)
        (same.chroma, richer.chroma) = (mapped.oklch.chroma, mapped.oklch.chroma + 0.005)
        #expect(mapped.inGamut(.sRGB))
        #expect(mapped.deltaE(to: PerceptualColor(oklch: same)) < 1e-6)
        #expect(!PerceptualColor(oklch: richer).inGamut(.sRGB))
    }

    @Test func mappingLeavesAColorThatFitsExactlyAsItIs() {
        let color = PerceptualColor(gamut: .sRGB, linear: SIMD3(0.2, 0.5, 0.7), alpha: 0.8)
        expectNoDifference(color.gamutMapped(to: .sRGB), color)
    }

    // --- [CONVERSIONS]

    @Test(arguments: [
        (SIMD3(0.950, 1, 1.089), SIMD3(1, 0, 0)), (SIMD3(1, 0, 0), SIMD3(0.450, 1.236, -0.019)), (SIMD3(0, 1, 0), SIMD3(0.922, -0.671, 0.263)), (SIMD3(0, 0, 1), SIMD3(0.153, -1.415, -0.449))
    ]) func oklabMatchesItsPublishedVectors(xyz: SIMD3<Double>, expected: SIMD3<Double>) { #expect(isClose(PerceptualColor(xyz: xyz).oklab, expected, within: 2e-3)) }

    @Test(arguments: [("#c0392b", "#c0392b"), (" #33669980 ", "#33669980"), ("fa0", "#ffaa00"), ("#fa08", "#ffaa0088")]) func hexNotationParsesShortAndAlphaForms(text: String, expected: String) {
        expectNoDifference(PerceptualColor(hex: text)?.formatted(.hex), expected)
    }

    @Test(arguments: ["", "#", "12", "12345", "1234567", "not-hex", "+ff000"]) func hexNotationRefusesOtherText(text: String) { expectNoDifference(PerceptualColor(hex: text), nil) }

    @Test(arguments: [
        (PerceptualColor.HexFormatStyle(prefix: "0x", isUppercase: true), 1.0, "0xC0392B"), (.init(opacity: .always), 1, "#c0392bff"), (.init(opacity: .never), 0.5, "#c0392b"),
        (.init(prefix: "", gamut: .displayP3), 0.4, "b1443466")
    ]) func hexStylesReadBackWhatTheyWrite(style: PerceptualColor.HexFormatStyle, alpha: Double, expected: String) throws {
        let color = try parsed("#c0392b").withAlpha(alpha)
        let text = color.formatted(style)
        expectNoDifference(text, expected)
        let restored = try style.parse(text)
        expectNoDifference(restored.formatted(style), expected)
        #expect(restored.deltaE(to: color) < 0.005)
        #expect(throws: ColorError.invalidHex("12345")) { try style.parse("12345") }
    }

    @Test(arguments: Gamut.allCases.flatMap { gamut in [(gamut, false, false), (gamut, true, false), (gamut, false, true), (gamut, true, true)] }) func quartzSpacesNameTheirGamut(
        gamut: Gamut, linear: Bool, extended: Bool
    ) throws {
        let space = try #require(gamut.colorSpace(linear: linear, extended: extended))
        expectNoDifference(Gamut(space), gamut)
        expectNoDifference(CGColorSpaceUsesExtendedRange(space), extended)
    }

    @Test func quartzSpacesOutsideTheGamutsNameNone() throws {
        expectNoDifference(Gamut(CGColorSpaceCreateDeviceGray()), nil)
        expectNoDifference(Gamut(try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))), nil)
        expectNoDifference(Gamut(try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))), .displayP3)
    }

    @Test func quartzColorsKeepWideComponentsAndHeadroom() throws {
        let color = PerceptualColor(gamut: .displayP3, linear: SIMD3(1.5, 0.2, 0.1), alpha: 0.5, headroom: 2)
        let restored = try #require(PerceptualColor(cgColor: color.cgColor))
        #expect(isClose(restored.xyz, color.xyz, within: 1e-6))
        expectNoDifference(restored.headroom, 2)
        expectNoDifference(restored.alpha, 0.5)
    }

    // --- [ADJUSTMENTS]

    @Test func aNeutralTakesTheChromaHueAndAlphaItIsGiven() {
        let colored = PerceptualColor(gamut: .sRGB, encoded: SIMD3(repeating: 0.5)).adjusted(in: .sRGB) { color in (color.chroma, color.hue, color.alpha) = (0.08, 120, 0.25) }
        #expect(isClose(colored.oklab, SIMD3(0.598181, -0.04, 0.069282), within: 1e-5))
        expectNoDifference(colored.alpha, 0.25)
    }

    @Test(arguments: [nil, .nan, .infinity] as [Double?]) func aColorWithoutAHueIsTheGrayOfItsLightness(hue: Double?) {
        let coral = PerceptualColor(oklch: .init(lightness: 0.6, chroma: 0.08, hue: 30))
        #expect(isClose(coral.adjusted { color in color.hue = hue }.oklab, SIMD3(0.6, 0, 0), within: 1e-6))
    }

    @Test func colorsThatFitStayAsTheyAreWhenNothingIsAdjusted() {
        let levels = [0, 1.0 / 255, 0.5, 240.0 / 255, 1]
        let cube = product(product(levels, levels), levels).lazy.map { plane, blue in SIMD3(plane.0, plane.1, blue) }
        cube.filter { $0.max() == 1 || $0.min() < 0.01 }.forEach { encoded in
            let adjusted = PerceptualColor(gamut: .sRGB, encoded: encoded).adjusted(in: .sRGB) { _ in }
            #expect(isClose(adjusted.encoded(.sRGB), encoded, within: 1e-3))
        }
        #expect(PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.4, 0.9)).adjusted(in: .sRGB) { color in color.chroma = .greatestFiniteMagnitude }.oklch.chroma > 0.15)
    }

    @Test func adaptationMapsItsSourceWhiteToTheDestination() {
        let tungsten = PerceptualColor(xyz: SIMD3(1.09850, 1, 0.35585))
        #expect(isClose(tungsten.adapted(from: tungsten).xyz, PerceptualColor.white.xyz, within: 1e-9))
        expectNoDifference(PerceptualColor.white.adapted(from: .black), .white)
        let beyondSight = PerceptualColor(gamut: .rec2020, linear: SIMD3(0, 0, 1))
        expectNoDifference(tungsten.adapted(from: beyondSight), tungsten)
    }

    @Test(arguments: [SIMD3(1.0, 0, 0), SIMD3(0, 1, 0)]) func invalidBradfordWhitesLeaveTheStimulusAlone(xyz: SIMD3<Double>) {
        let white = PerceptualColor(xyz: xyz)
        let sample = PerceptualColor(xyz: SIMD3(0.1, 0.2, 0.3), alpha: 0.1, headroom: 2)
        expectNoDifference(sample.adapted(from: white), sample)
        expectNoDifference(sample.adapted(from: .white, to: white), sample)
    }

    // --- [MIXING]

    @Test(arguments: [(PerceptualColor.Interpolation.encoded(.sRGB), 0.5), (.linear, 0.735357), (.oklab, 0.388573)]) func mixingSpacesDecideTheMidpointOfBlackAndWhite(
        space: PerceptualColor.Interpolation, expected: Double
    ) { #expect(isClose(PerceptualColor.black.mixed(with: .white, in: space).encoded(.sRGB), SIMD3(repeating: expected), within: 1e-5)) }

    @Test(arguments: [
        (PerceptualColor.Interpolation.Hue.shorter, 350.0, 10.0, 0.0), (.longer, 350, 10, 180), (.increasing, 350, 10, 0), (.decreasing, 350, 10, 180), (.unconstrained, 350, 10, 180),
        (.longer, 30, 30, 210), (.decreasing, 30, 30, 30), (.increasing, 30, 30, 30)
    ]) func hueArcsTravelInTheirDirection(path: PerceptualColor.Interpolation.Hue, from: Double, to: Double, expected: Double) throws {
        let (start, end) = (PerceptualColor(oklch: .init(lightness: 0.6, chroma: 0.05, hue: from)), PerceptualColor(oklch: .init(lightness: 0.6, chroma: 0.05, hue: to)))
        let hue = try #require(start.mixed(with: end, in: .oklch(path)).oklch.hue)
        #expect(abs((hue - expected).remainder(dividingBy: 360)) < 1e-6)
    }

    @Test func premultipliedMixingIgnoresTheColorOfClearPixels() {
        let mixed = PerceptualColor.white.mixed(with: .clear, in: .linear)
        #expect(isClose(mixed.xyz, PerceptualColor.white.xyz, within: 1e-12))
        expectNoDifference(mixed.alpha, 0.5)
        #expect(PerceptualColor.white.mixed(with: .clear, in: .linear, premultiplied: false).luminance < 0.6)
    }

    @Test(arguments: [false, true], [false, true]) func aBarelyVisibleColorKeepsItsShareOfAMix(isReversed: Bool, isBlue: Bool) {
        let solid = PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0), headroom: 2)
        let faint = PerceptualColor(gamut: .sRGB, linear: isBlue ? SIMD3(0, 0, 1) : SIMD3(1, 0, 0), alpha: 0x1p-54, headroom: 4)
        let ratio = 1.0.nextDown
        let mixed = isReversed ? faint.mixed(with: solid, ratio: 1 - ratio, in: .linear) : solid.mixed(with: faint, ratio: ratio, in: .linear)
        let expected = isBlue ? SIMD3(2.0 / 3, 0, 1.0 / 3) : SIMD3(1, 0, 0)
        #expect(isClose(mixed.linear(.sRGB), expected, within: 1e-12))
        #expect(abs(mixed.alpha - 0x3p-54) <= Double(0x3p-54).ulp)
        expectNoDifference(mixed.headroom, 4)
    }

    @Test(arguments: [PerceptualColor.Interpolation.Hue.shorter, .longer]) func positiveHalfTurnsKeepTheirDirection(path: PerceptualColor.Interpolation.Hue) {
        expectNoDifference(path.interpolate(30, 210, ratio: 0.5), 120)
    }

    @Test func mixingWithANeutralKeepsTheOnlyHueThereIs() {
        let coral = PerceptualColor(oklch: .init(lightness: 0.6, chroma: 0.12, hue: 30))
        #expect(isClose(coral.mixed(with: .white, in: .oklch()).oklch.hue, 30, within: 1e-3))
        #expect(isClose(PerceptualColor.white.mixed(with: coral, in: .oklch()).oklch.hue, 30, within: 1e-3))
    }

    @Test(arguments: [(-3.0, PerceptualColor.black), (.nan, .black), (7, .white)]) func ratiosBeyondAnEndStopAtItsColor(ratio: Double, expected: PerceptualColor) {
        expectNoDifference(PerceptualColor.black.mixed(with: .white, ratio: ratio), expected)
    }

    @Test func layersOverATranslucentOneWeighByWhatShowsThrough() {
        let red = PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0), alpha: 0.5, headroom: 2)
        let blue = PerceptualColor(gamut: .sRGB, linear: SIMD3(0, 0, 1), alpha: 0.5, headroom: 4)
        let layered = red.composited(over: blue)
        #expect(isClose(layered.linear(.sRGB), SIMD3(2.0 / 3, 0, 1.0 / 3), within: 1e-9))
        let drawn = SIMD4<Double>(layered.linearRGBA(.sRGB, premultiplied: true))
        #expect(isClose(SIMD3(drawn.x, drawn.y, drawn.z), SIMD3(0.5, 0, 0.25), within: 1e-6))
        expectNoDifference(drawn.w, 0.75)
    }

    @Test(arguments: [(1.0, 4.0), (0, 2)]) func headroomComesFromTheBrightestLayerThatShows(alpha: Double, expected: Double) {
        let bright = PerceptualColor(xyz: .one, alpha: alpha, headroom: 4)
        let dim = PerceptualColor(xyz: .one, headroom: 2)
        expectNoDifference(dim.withAlpha(0.5).composited(over: bright).headroom, expected)
        expectNoDifference(bright.composited(over: dim).headroom, expected)
        expectNoDifference(dim.mixed(with: bright).headroom, expected)
        expectNoDifference(ColorGradient(colors: [dim, bright]).average()?.headroom, expected)
    }

    @Test func hiddenLightCannotChangeASingleVisibleLayer() {
        let visible = PerceptualColor(xyz: SIMD3(0.1, 0.2, 0.3), alpha: 0.1, headroom: 2)
        let hidden = PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0), alpha: 0, headroom: 8)
        expectNoDifference(visible.composited(over: hidden), visible)
        expectNoDifference(hidden.composited(over: visible), visible)
        expectNoDifference(hidden.composited(over: visible.withAlpha(0)), .clear)
        expectNoDifference(visible.withAlpha(1).composited(over: hidden.withAlpha(1)), visible.withAlpha(1))
    }

    // --- [DIFFERENCES]

    @Test(arguments: sharmaPairs) func cie2000MatchesThePublishedPairs(reference: SIMD3<Double>, sample: SIMD3<Double>, difference: Double) {
        let (first, second) = (PerceptualColor(cieLab: reference), PerceptualColor(cieLab: sample))
        #expect(abs(first.deltaE(to: second, method: .cie2000) - difference) < 1e-4)
        #expect(abs(second.deltaE(to: first, method: .cie2000) - difference) < 1e-4)
    }

    @Test(arguments: [(318.31, 0.2, 40.7625097), (31.83, 0, 33.6414064)]) func cam16DifferencesDependOnTheLightTheyAreSeenIn(adapting: Double, surround: Double, expected: Double) {
        let conditions = ViewingConditions(white: PerceptualColor(xyz: SIMD3(0.9505, 1, 1.0888)), adapting: adapting, background: 0.2, surround: surround)
        let (gray, coral) = (PerceptualColor(xyz: SIMD3(0.1901, 0.2, 0.2178)), PerceptualColor(xyz: SIMD3(0.5706, 0.4306, 0.3196)))
        #expect(abs(gray.deltaE(to: coral, method: .cam16(conditions)) - expected) < 1e-6)
    }

    @Test func cie76IsTheStraightDistanceInLab() { #expect(abs(PerceptualColor(cieLab: SIMD3(50, 0, 0)).deltaE(to: PerceptualColor(cieLab: SIMD3(62, 3, 4)), method: .cie76) - 13) < 1e-9) }

    @Test func coverageAffectsVisibleDistanceOnlyAfterCompositing() {
        let white = PerceptualColor(xyz: PerceptualColor.white.xyz, alpha: 0.125, headroom: 4)
        #expect(abs(white.deltaE(to: .black) - 1) < 1e-6)
        #expect(abs(white.composited(over: .black).deltaE(to: .black) - 0.5) < 1e-6)
        #expect(white.composited(over: .white).deltaE(to: .white) < 1e-6)
    }

    // --- [CONTRAST]

    @Test(arguments: [("#767676", "#ffffff", 4.542225), ("#0000ff", "#ffffff", 8.592471), ("#ff0000", "#000000", 5.252), ("#000000", "#ffffff", 21), ("#808080", "#808080", 1)])
    func wcagRatiosIgnoreWhichColorIsTheInk(first: String, second: String, ratio: Double) throws {
        let (first, second) = try (parsed(first), parsed(second))
        #expect(isClose(first.contrast(against: second), ratio, within: 1e-5))
        #expect(isClose(second.contrast(against: first), ratio, within: 1e-5))
    }

    @Test(arguments: [("#888", "#fff", 63.056470), ("#fff", "#888", -68.541464), ("#000", "#aaa", 58.146263), ("#aaa", "#000", -56.241133), ("#123", "#def", 91.668308), ("#def", "#123", -93.067700)])
    func apcaMatchesItsPublishedValuesInBothPolarities(ink: String, paper: String, expected: Double) throws {
        #expect(try isClose(parsed(ink).contrast(against: parsed(paper), algorithm: .apca), expected, within: 1e-5))
    }

    @Test func foregroundFlipsWhereBlackAndWhiteContrastEqually() {
        let crossover = (1.05 * 0.05).squareRoot() - 0.05
        #expect(PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: crossover - 1e-6)).prefersLightForeground)
        #expect(!PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: crossover + 1e-6)).prefersLightForeground)
    }

    @Test func contrastCompositesTranslucentLayersAndNeedsAnOpaqueBackdrop() {
        let (ink, paper) = (PerceptualColor.black.withAlpha(0.8), PerceptualColor.white.withAlpha(0.5))
        expectNoDifference(ink.contrast(against: paper), nil)
        expectNoDifference(ink.margin(.text, against: [paper]), 0)
        #expect(isClose(ink.contrast(against: paper, backing: .black), 11.0 / 3, within: 1e-6))
        #expect(isClose(ink.contrast(against: paper, backing: .white), 4.2, within: 1e-6))
    }

    @Test(arguments: [Double.nan, .infinity]) func minimumsNoColorReachesAreNeverMet(minimum: Double) {
        expectNoDifference(PerceptualColor.white.margin(Contrast(wcag21: 4.5, apca: minimum), against: [.black]), 0)
        #expect(PerceptualColor.black.meets(Contrast(apca: 0), against: [.black]))
    }

    @Test func solverFindsTheNearestShadeReadableOnEveryBackdrop() throws {
        let ink = PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.26))
        let solution = ink.withContrast(Contrast(wcag21: 4.5), against: [.black, .white])
        #expect(solution.isMet)
        #expect(try #require(solution.color.contrast(against: .black)) >= 4.5)
        #expect(isClose(solution.color.contrast(against: .white), 4.5, within: 1e-5))
    }

    @Test func solverReportsTheBestMarginOfAnImpossibleMinimum() {
        let ink = PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.26))
        let solution = ink.withContrast(Contrast(wcag21: 4.6), against: [.black, .white])
        #expect(!solution.isMet)
        #expect(abs(solution.color.luminance - (21.0.squareRoot() - 1) * 0.05) < 1e-4)
        #expect(abs(solution.margin - 21.0.squareRoot() / 4.6) < 1e-5)
    }

    @Test(arguments: [(Contrast.Direction?.none, 0.79), (.lighter, 0.79), (.darker, 0.0025)]) func solverMovesTowardTheStatedSide(direction: Contrast.Direction?, expected: Double) {
        let (ink, paper) = (PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.3)), PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.16)))
        #expect(abs(ink.withContrast(Contrast(wcag21: 4), against: [paper], toward: direction).color.luminance - expected) < 1e-5)
    }

    @Test(arguments: [0.445, 0.46, 0.475]) func solverFindsTheNarrowGapBetweenCloseBackdrops(ink: Double) {
        let backdrops = [0.3, 0.3735, 0.44].map { luminance in PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: luminance)) }
        let solution = PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: ink)).withContrast(Contrast(wcag21: 1.08), against: backdrops, toward: .darker)
        #expect(abs(solution.color.luminance - ((0.3735 + 0.05) / 1.08 - 0.05)) < 1e-5)
    }

    @Test func readableColorsStayAsTheyAreUnlessAGamutIsAsked() {
        let red = PerceptualColor(gamut: .displayP3, linear: SIMD3(1, 0, 0), headroom: 2)
        expectNoDifference(red.withContrast(.ui, against: [.black]).color, red)
        #expect(red.withContrast(.ui, against: [.black], in: .sRGB).color.inGamut(.sRGB))
    }

    @Test func tonesMeetEachMinimumInTheHueOfTheirSeed() throws {
        let seed = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.4, 0.9))
        let levels: [Contrast] = [.ui, .text, .body]
        let tones = seed.tones(levels, against: [.white]).map(\.color)
        try #require(tones.count == levels.count)
        let hue = try #require(seed.oklch.hue)
        zip(tones, levels).forEach { tone, minimum in
            #expect(tone.meets(minimum, against: [.white]))
            #expect(tone.inGamut(.sRGB))
            #expect(isClose(tone.oklch.hue, hue, within: 0.1))
        }
        #expect(tones.adjacentPairs().allSatisfy { lighter, darker in lighter.luminance > darker.luminance })
    }

    @Test func tonesTurnWithTheirLightnessAndKeepTheirOpacity() throws {
        let seed = PerceptualColor(oklch: .init(lightness: 0.5, chroma: 0.1, hue: 200, alpha: 0.95))
        let tones = seed.tones([.ui, .body], against: [.white], hueShift: 40)
        try #require(tones.count == 2)
        tones.forEach { solution in
            let tone = solution.color.oklch
            #expect(isClose(tone.hue, 200 + 40 * (tone.lightness - 0.5), within: 0.1))
            expectNoDifference(tone.alpha, 0.95)
        }
    }

    @Test func increasedContrastRaisesCustomMinimumsToTheNextLevel() {
        expectNoDifference(Contrast.ui.promoted(for: .increased), .large)
        expectNoDifference(Contrast(wcag21: 5).promoted(for: .increased), Contrast(wcag21: 7))
        expectNoDifference(Contrast.body.promoted(for: .increased), .body)
        expectNoDifference(Contrast.text.promoted(for: .increased, through: [.ui, Contrast(wcag21: 10)]), Contrast(wcag21: 10, apca: 60))
    }

    // --- [DEFICIENCIES]

    @Test(arguments: [
        (ColorDeficiency.Cone.l, 0.0, SIMD3(1.0, 0, 0)), (.l, 0.5, SIMD3(0.458064, 0.092785, -0.007494)), (.l, 1, SIMD3(0.152286, 0.114503, -0.003882)), (.m, 0, SIMD3(1, 0, 0)),
        (.m, 0.5, SIMD3(0.547494, 0.181692, -0.01041)), (.m, 0.55, SIMD3(0.523179, 0.1934455, -0.0107705)), (.m, 1, SIMD3(0.367322, 0.280085, -0.01182)), (.l, -1, SIMD3(1, 0, 0)),
        (.m, 3, SIMD3(0.367322, 0.280085, -0.01182)), (.m, .nan, SIMD3(1, 0, 0))
    ]) func anomaliesFollowTheMatricesOfMachado(cone: ColorDeficiency.Cone, severity: Double, red: SIMD3<Double>) {
        let simulated = ColorDeficiency.anomaly(cone: cone, severity: severity).simulate(PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0), alpha: 0.4))
        #expect(isClose(simulated.linear(.sRGB), red, within: 1e-9))
        #expect(simulated.alpha == 0.4)
    }

    @Test(arguments: ColorDeficiency.dichromacies) func dichromaciesLeaveNeutralsAloneAndRepeatWithoutEffect(deficiency: ColorDeficiency) {
        let once = deficiency.simulate(PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.55, 0.45, 0.4)))
        #expect(deficiency.simulate(.white).deltaE(to: .white) < 1e-3)
        #expect(deficiency.simulate(once).deltaE(to: once) < 1e-6)
    }

    @Test(arguments: [(-1, 0), (0.25, 0.25), (1, 1), (.nan, 0)]) func blueConeAnomalyTakesItsShareOfTheDichromacy(severity: Double, share: Double) {
        let blue = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.4, 0.9))
        let lost = ColorDeficiency.dichromacy(cone: .s).simulate(blue).xyz - blue.xyz
        #expect(!isClose(lost, .zero, within: 0.1))
        #expect(isClose(ColorDeficiency.anomaly(cone: .s, severity: severity).simulate(blue).xyz, blue.xyz + lost * share, within: 1e-9))
    }

    @Test func monochromacyLeavesLuminanceAlone() {
        let coral = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.9, 0.4, 0.3))
        let seen = ColorDeficiency.monochromacy.simulate(coral)
        expectNoDifference(seen.oklch.hue, nil)
        #expect(abs(seen.luminance - coral.luminance) < 1e-9)
    }

    @Test(arguments: ColorDeficiency.dichromacies + [.anomaly(cone: .m, severity: 0.5), .anomaly(cone: .s, severity: 0.5), .monochromacy]) func translucentColorsStayTranslucentForEveryKindOfSight(
        deficiency: ColorDeficiency
    ) {
        let coral = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.9, 0.4, 0.3), alpha: 0.4, headroom: 2)
        let colors = [deficiency.simulate(coral), deficiency.daltonize(coral), deficiency.daltonize(coral) { error in error }]
        expectNoDifference(colors.map(\.alpha), [0.4, 0.4, 0.4])
        expectNoDifference(colors.map(\.headroom), [2, 2, 2])
    }

    @Test func daltonizingSeparatesColorsConfusableAtTheirSimulatedDistance() {
        let (red, green) = (PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.80, 0.14, 0.14)), PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.18, 0.62, 0.16)))
        let deficiency = ColorDeficiency.dichromacy(cone: .m)
        let distance = deficiency.simulate(red).deltaE(to: deficiency.simulate(green))
        #expect(distance < red.deltaE(to: green))
        #expect(red.isConfusable(with: green, under: [deficiency], minimumDistance: distance + 1e-9))
        #expect(!red.isConfusable(with: green, under: [deficiency], minimumDistance: distance - 1e-9))
        #expect(deficiency.simulate(deficiency.daltonize(red)).deltaE(to: deficiency.simulate(deficiency.daltonize(green))) > distance)
        #expect(isClose(deficiency.daltonize(red) { _ in SIMD3(0, 0, 0.1) }.linear(.sRGB), red.linear(.sRGB) + SIMD3(0, 0, 0.1), within: 1e-9))
    }
}

struct ViewingConditionsTests {
    private static let sample = PerceptualColor(xyz: SIMD3(0.1901, 0.2, 0.2178))
    private static let amber = PerceptualColor(xyz: SIMD3(0.45, 0.4, 0.1))
    private static let daylight = conditions(adapting: 318.31, surround: 0.2)

    private static func conditions(adapting: Double, surround: Double, adaptation: ViewingConditions.Adaptation = .partial) -> ViewingConditions {
        ViewingConditions(white: PerceptualColor(xyz: SIMD3(0.9505, 1, 1.0888)), adapting: adapting, background: 0.2, surround: surround, adaptation: adaptation)
    }

    @Test func whitesWithoutLightReadAsDaylight() { expectNoDifference(ViewingConditions(white: .black, adapting: 40, background: 0.2, surround: 0.2).white, .white) }

    @Test func storedConditionsReadAsTheyWereWritten() throws {
        let stored = Data(#"{"white":{"xyz":[0.9505,1,1.0888],"alpha":1},"adapting":318.31,"background":0.2,"surround":0.2,"glare":0,"adaptation":"partial"}"#.utf8)
        #expect(try JSONDecoder().decode(ViewingConditions.self, from: stored).correlates(of: Self.sample) == Self.daylight.correlates(of: Self.sample))
    }

    @Test(arguments: [(1.0, 40.0), (0.18, 40), (0, 1)]) func aNewSurroundKeepsTheLightOfTheDisplay(before: Double, adapting: Double) {
        func gray(_ luminance: Double) -> PerceptualColor { PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: luminance)) }
        let moved = ViewingConditions(luminance: 80, ambient: 16, background: gray(before)).surrounded(by: gray(0.5))
        #expect(abs(moved.adapting - adapting) < 1e-6)
        #expect(abs(moved.background - 0.5) < 1e-9)
    }

    // --- [APPEARANCE]

    private static let references: [(ViewingConditions.Model, ViewingConditions, PerceptualColor, ViewingConditions.Correlates)] = [
        (
            ViewingConditions.Model.cam16, daylight, sample,
            ViewingConditions.Correlates(
                lightness: 41.7312079, brightness: 195.371709, chroma: 0.10335574, colorfulness: 0.10743677, saturation: 2.34501507, hue: 217.0679598, hueQuadrature: 275.5949861)
        ),
        (
            .hellwig2022, daylight, sample,
            ViewingConditions.Correlates(
                lightness: 41.7312079, brightness: 55.8523227, chroma: 0.02576362, colorfulness: 0.03398898, saturation: 0.06085509, hue: 217.0679598, hueQuadrature: 275.5949861)
        ),
        (
            .cam16, conditions(adapting: 31.83, surround: 0.1), amber,
            ViewingConditions.Correlates(
                lightness: 66.1087327, brightness: 178.7136451, chroma: 43.545812, colorfulness: 37.3620149, saturation: 45.7231653, hue: 66.3531252, hueQuadrature: 63.0998202)
        ),
        (
            .cam16, conditions(adapting: 31.83, surround: 0), amber,
            ViewingConditions.Correlates(
                lightness: 69.1891516, brightness: 205.4047004, chroma: 39.7219288, colorfulness: 34.0811487, saturation: 40.7335183, hue: 66.9690925, hueQuadrature: 64.0177848)
        ),
        (
            .cam16, conditions(adapting: 31.83, surround: 0.2, adaptation: .discounted), amber,
            ViewingConditions.Correlates(
                lightness: 61.6406161, brightness: 147.6647045, chroma: 47.2266815, colorfulness: 40.5201763, saturation: 52.3838378, hue: 64.9114642, hueQuadrature: 60.9599389)
        )
    ]

    @Test(arguments: references) func correlatesMatchTheReferenceImplementation(
        model: ViewingConditions.Model, conditions: ViewingConditions, color: PerceptualColor, expected: ViewingConditions.Correlates
    ) {
        let measured = conditions.correlates(of: color, model: model)
        let paths: [KeyPath<ViewingConditions.Correlates, Double>] = [\.lightness, \.brightness, \.chroma, \.colorfulness, \.saturation, \.hue, \.hueQuadrature]
        paths.forEach { path in #expect(abs(measured[keyPath: path] - expected[keyPath: path]) <= 1e-5 * max(1, abs(expected[keyPath: path])), "\(path)") }
    }

    private static let inverses = references.flatMap { model, conditions, color, appearance in
        let light: [ViewingConditions.Lightness] = [.lightness(appearance.lightness), .brightness(appearance.brightness)]
        let strength: [ViewingConditions.Chroma] = [.chroma(appearance.chroma), .colorfulness(appearance.colorfulness), .saturation(appearance.saturation)]
        let hues: [ViewingConditions.Hue] = [.angle(appearance.hue), .quadrature(appearance.hueQuadrature)]
        return product(product(light, strength), hues).map { pair, hue in (model, conditions, color, pair.0, pair.1, hue) }
    }

    @Test(arguments: inverses) func everyCorrelateInvertsToItsColor(
        model: ViewingConditions.Model, conditions: ViewingConditions, color: PerceptualColor, lightness: ViewingConditions.Lightness, chroma: ViewingConditions.Chroma, hue: ViewingConditions.Hue
    ) throws {
        let restored = try #require(conditions.color(lightness, chroma, hue, model: model))
        #expect(isClose(restored.xyz, color.xyz, within: 1e-6))
    }

    @Test(arguments: ViewingConditions.Model.allCases) func hueTurnsReturnToTheSameBlue(model: ViewingConditions.Model) throws {
        let blue = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.24, 0.56, 0.88))
        let appearance = Self.daylight.correlates(of: blue, model: model)
        let angles: [ViewingConditions.Hue] = [.angle(appearance.hue), .angle(appearance.hue + 360), .quadrature(appearance.hueQuadrature), .quadrature(appearance.hueQuadrature - 400)]
        try angles.forEach { hue in
            let restored = try #require(Self.daylight.color(.brightness(appearance.brightness), .colorfulness(appearance.colorfulness), hue, model: model))
            #expect(isClose(restored.xyz, blue.xyz, within: 1e-6), "\(hue)")
        }
    }

    @Test(arguments: [
        (ViewingConditions.Lightness.lightness(0), ViewingConditions.Chroma.chroma(1), ViewingConditions.Hue.angle(0), ViewingConditions.Model.cam16),
        (.lightness(50), .saturation(-1), .angle(0), .cam16), (.lightness(50), .chroma(1), .angle(.nan), .cam16), (.lightness(50), .chroma(1_000), .angle(270), .cam16),
        (.lightness(100), .colorfulness(1_000_000), .angle(0), .hellwig2022), (.brightness(.leastNonzeroMagnitude), .saturation(0), .angle(0), .cam16),
        (.brightness(.leastNonzeroMagnitude), .chroma(0), .angle(0), .hellwig2022)
    ]) func anAppearanceNoLightHasIsNoColor(lightness: ViewingConditions.Lightness, chroma: ViewingConditions.Chroma, hue: ViewingConditions.Hue, model: ViewingConditions.Model) {
        expectNoDifference(Self.daylight.color(lightness, chroma, hue, model: model), nil)
    }

    @Test(arguments: ViewingConditions.Model.allCases, [50.0, 100, 110]) func aNeutralRunsFromBlackPastWhite(model: ViewingConditions.Model, lightness: Double) throws {
        let neutral = try #require(Self.daylight.color(.lightness(lightness), .chroma(0), .angle(0), model: model))
        #expect(isClose(Self.daylight.correlates(of: neutral, model: model).lightness, lightness, within: 1e-6))
        #expect(neutral.luminance.isFinite)
        #expect(neutral.luminance > (lightness > 100 ? 1 : 0))
    }

    @Test(arguments: ViewingConditions.Model.allCases) func zeroStrengthAndLightAreBlack(model: ViewingConditions.Model) {
        expectNoDifference(Self.daylight.color(.lightness(0), .chroma(0), .angle(0), model: model), .black)
        expectNoDifference(Self.daylight.color(.brightness(0), .saturation(0), .quadrature(0), model: model), .black)
    }

    // --- [GLARE]

    @Test func zeroGlareKeepsEvenHiddenLight() {
        let hidden = PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0), alpha: 0, headroom: 2)
        expectNoDifference(Self.daylight.withGlare(hidden), hidden)
        expectNoDifference(Self.daylight.withoutGlare(hidden), hidden)
        expectNoDifference(ViewingConditions.sRGB.corresponding(hidden), hidden)
    }

    @Test(arguments: [(1.0, 2.0 / 35), (0.5, 1.0 / 30)]) func glareAddsTheWhitesShareToAssociatedLight(opacity: Double, coverage: Double) {
        let white = PerceptualColor.white.withAlpha(opacity)
        let conditions = ViewingConditions(white: white, adapting: 40, background: 0.2, surround: 0.2, glare: 0.05)
        let color = PerceptualColor(xyz: SIMD3(0.1, 0.2, 0.3), alpha: 0.01, headroom: 2)
        let veiled = conditions.withGlare(color)
        let expected = (color.xyz * color.alpha + white.xyz * (0.05 * opacity)) / 1.05
        #expect(abs(veiled.alpha - coverage) < 1e-15)
        #expect(isClose(veiled.xyz * veiled.alpha, expected, within: 1e-15))
        let restored = conditions.withoutGlare(veiled)
        #expect(isClose(restored.xyz, color.xyz, within: 1e-12))
        #expect(abs(restored.alpha - color.alpha) < 1e-15)
        expectNoDifference([veiled.headroom, restored.headroom], [2, 2])
        let floor = 0.05 * opacity / 1.05
        let above = conditions.withoutGlare(color.withAlpha(floor.nextUp))
        #expect(above.alpha > 0)
        #expect(isClose(above.xyz * above.alpha, color.xyz * (1.05 * floor.nextUp) - white.xyz * (0.05 * opacity), within: 1e-15))
    }

    @Test func theDisplayVeilReplacesTheViewingVeil() {
        let conditions = ViewingConditions(adapting: 40, background: 0.2, surround: 0.2, glare: 0.05)
        let color = PerceptualColor(xyz: SIMD3(0.1, 0.2, 0.3), alpha: 0.01, headroom: 2)
        let displayed = conditions.corresponding(color)
        #expect(abs(displayed.alpha - 167.0 / 3500) < 1e-15)
        #expect(isClose(displayed.xyz, (color.xyz * 101 + PerceptualColor.white.xyz * 400) / 501, within: 1e-12))
        expectNoDifference(displayed.headroom, 2)
    }

    @Test func glareTakenOffBelowItsFloorLeavesNothingAndAboveItsCeilingReachesOn() {
        let conditions = ViewingConditions(white: PerceptualColor.white.withAlpha(0.5), adapting: 40, background: 0.2, surround: 0.2, glare: 0.05)
        let (hidden, solid) = (PerceptualColor(xyz: .one, alpha: 0, headroom: 2), PerceptualColor(xyz: SIMD3(0.1, 0.2, 0.3), headroom: 2))
        expectNoDifference([hidden, solid].map { color in conditions.withGlare(color).alpha }, [0.025 / 1.05, 1.025 / 1.05])
        let cleared = PerceptualColor(xyz: .zero, alpha: 0, headroom: 2)
        expectNoDifference([solid.withAlpha(0.01), conditions.withGlare(hidden)].map(conditions.withoutGlare), [cleared, cleared])
        expectNoDifference(conditions.withoutGlare(conditions.withGlare(solid)).alpha, 1)
        expectNoDifference(conditions.step(from: .black, toward: .white, by: 0.1).alpha, 1)
        let beyond = conditions.withoutGlare(PerceptualColor(xyz: PerceptualColor.white.xyz / 2))
        #expect(isClose(beyond.xyz, PerceptualColor.white.xyz * 20 / 41, within: 1e-12))
        expectNoDifference(beyond.alpha, 1)
    }

    @Test func glareLowersContrastAndTakingItOffRestoresTheColor() throws {
        let conditions = ViewingConditions(adapting: 40, background: 0.2, surround: 0.69, glare: 0.25)
        let color = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.5, 0.8), alpha: 0.5)
        let restored = conditions.withoutGlare(conditions.withGlare(color))
        #expect(isClose(restored.xyz, color.xyz, within: 1e-9))
        #expect(abs(restored.alpha - color.alpha) < 1e-9)
        let veiled = try #require(PerceptualColor.black.contrast(against: .white, view: conditions.corresponding))
        #expect(abs(veiled - 1.05 / 0.242) < 1e-9)
    }
}

struct ColorGradientTests {
    private static let blue = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.1, 0.3, 0.9))
    private static let coral = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.95, 0.35, 0.25))

    // --- [STOPS]

    @Test(arguments: [(0.75, [0.5, 0.75]), (7, [0.5, 1]), (-2, [0, 0.5]), (.nan, [0, 0.5])] as [(Double, [Double])]) func aMovedStopStaysInOrderAndInsideItsGradient(
        location: Double, expected: [Double]
    ) {
        var gradient = ColorGradient(stops: [.init(color: Self.coral, location: 0.5), .init(color: Self.blue, location: 0.25)])
        let first = gradient.stops[0].id
        gradient.stops[id: first]?.location = location
        expectNoDifference(gradient.stops.map(\.location), expected)
        gradient.stops[id: first]?.location = 0.25
        expectNoDifference(gradient.stops.map(\.color), [Self.blue, Self.coral])
        expectNoDifference(gradient.stops.map(\.location), [0.25, 0.5])
    }

    // --- [SAMPLING]

    @Test func aGradientWithoutStopsHasNoColor() { expectNoDifference([ColorGradient().color(at: 0.5), ColorGradient().average()], [nil, nil]) }

    @Test func hardEdgesTakeTheLaterStopAndEndsHoldTheirColor() throws {
        let gradient = ColorGradient(stops: [.init(color: .black, location: 0.5), .init(color: .white, location: 0.5)])
        let restored = try JSONDecoder().decode(ColorGradient.self, from: JSONEncoder().encode(gradient))
        expectNoDifference(restored.stops, gradient.stops)
        let locations = [-1, Double.nan, 0.5.nextDown, 0.5, 0.5.nextUp, 2]
        expectNoDifference(locations.map(restored.color), [.black, .black, .black, .white, .white, .white])
        expectNoDifference(restored.evenlySpaced(1), [.white])
    }

    @Test(arguments: [
        ([PerceptualColor.black, .white], [0.5, 0.75], PerceptualColor.Interpolation.linear, false, 0.375, 1.0), ([.black, .white], [0, 1], .oklab, false, 0.25, 1),
        ([.white, .clear], [0, 1], .linear, false, 1, 0.5), ([.white, .clear], [0, 1], .linear, true, 0.5, 1)
    ]) func theAverageWeighsEachColorByItsLengthAndCoverage(
        colors: [PerceptualColor], locations: [Double], interpolation: PerceptualColor.Interpolation, ignoresAlpha: Bool, luminance: Double, alpha: Double
    ) throws {
        let stops = zip(colors, locations).map { color, location in ColorGradient.Stop(color: color, location: location) }
        let gradient = ColorGradient(stops: stops, interpolation: interpolation)
        let average = try #require(gradient.average(ignoringAlpha: ignoresAlpha))
        #expect(abs(average.luminance - luminance) < 0.005)
        #expect(abs(average.alpha - alpha) < 1e-6)
    }

    @Test func theAverageOfOneColorIsThatColor() {
        let faint = PerceptualColor(xyz: SIMD3(0.1, 0.2, 0.3), alpha: 0.1, headroom: 2)
        let gradients = [faint, faint.withAlpha(0)].map { color in ColorGradient(colors: [color]) }
        expectNoDifference(gradients.map { gradient in gradient.average() }, [faint, .clear])
        expectNoDifference(gradients.map { gradient in gradient.average(ignoringAlpha: true) }, [faint.withAlpha(1), faint.withAlpha(1)])
        let bright = PerceptualColor(xyz: SIMD3(repeating: 0x1p1023))
        expectNoDifference(ColorGradient(colors: [bright, bright], interpolation: .linear).average(), bright)
    }

    @Test(arguments: [(0.5, 1, 2), (0.75, 1, 8), (0.75, 0, 2)] as [(Double, Double, Double)]) func onlyAColorWithLengthRaisesTheHeadroomOfTheAverage(
        end: Double, alpha: Double, expected: Double
    ) throws {
        let peaks = [PerceptualColor(xyz: .zero, headroom: 2), PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0), alpha: alpha, headroom: 8), PerceptualColor(xyz: .one, headroom: 1)]
        let gradient = ColorGradient(stops: zip(peaks, [0.5, 0.5, end]).map { color, location in ColorGradient.Stop(color: color, location: location) }, interpolation: .linear)
        expectNoDifference(gradient.average()?.headroom, expected)
        expectNoDifference(gradient.average(ignoringAlpha: true)?.headroom, end == 0.5 ? 2 : 8)
        expectNoDifference(try #require(gradient.cgGradient()).contentHeadroom, 8)
    }

    @Test func theLongerArcTurnsBetweenTwoStopsAndNeverAroundOne() throws {
        let color = PerceptualColor(oklch: .init(lightness: 0.65, chroma: 0.08, hue: 30))
        func hues(_ colors: [PerceptualColor?]) -> [Double?] { colors.map { color in color?.oklch.hue?.rounded() } }
        let locations = [0, 0.25, 0.5, 0.75, 1]
        let (lone, pair) = (ColorGradient(colors: [color], interpolation: .oklch(.longer)), ColorGradient(colors: [color, color], interpolation: .oklch(.longer)))
        expectNoDifference(hues(locations.map(lone.color)), [30, 30, 30, 30, 30])
        expectNoDifference(hues(locations.map(pair.color)), [30, 120, 210, 300, 30])
        let short = ColorGradient(stops: [.init(color: color, location: 0.5), .init(color: color, location: 0.50390625)], interpolation: .oklch(.longer))
        let targets = [30.0, 120, 210, 300, 30].map { hue in PerceptualColor(oklch: .init(lightness: 0.65, chroma: 0.08, hue: hue)) }
        let spaced = short.evenlySpaced(targets.count)
        try #require(spaced.count == targets.count)
        let encoded = pair.approximated(in: .encoded(.sRGB))
        let pixels = try Self.pixels(of: #require(pair.cgGradient()))
        try targets.enumerated().forEach { index, target in
            #expect(spaced[index].deltaE(to: target) < 1e-6)
            let approximation = try #require(encoded.color(at: locations[index]))
            #expect(approximation.deltaE(to: target) < 0.005)
            let drawn = pixels[index * 25]
            #expect(PerceptualColor(gamut: .displayP3, linear: SIMD3(Double(drawn.x), Double(drawn.y), Double(drawn.z))).deltaE(to: target) < 0.005)
        }
    }

    @Test(arguments: [[], [PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0))]]) func zeroWidthColorsBetweenTheSidesOfAJumpAddNoDistance(hidden: [PerceptualColor]) {
        let jump = ([PerceptualColor.white] + hidden + [.black]).map { color in ColorGradient.Stop(color: color, location: 0.5) }
        let gradient = ColorGradient(stops: [.init(color: .black, location: 0.5.nextDown)] + jump, interpolation: .linear)
        expectNoDifference(gradient.color(at: 0.5), .black)
        expectNoDifference(gradient.evenlySpaced(3), [.black, .white, .black])
        expectNoDifference(gradient.average()?.xyz, PerceptualColor.white.xyz * ((0.5 - 0.5.nextDown) / 2))
    }

    @Test func anExcursionBetweenRegularSamplesStillTravelsBothWays() {
        let gradient = ColorGradient(stops: [.init(color: .black, location: 0.5), .init(color: .white, location: 0.502), .init(color: .black, location: 0.504)], interpolation: .linear)
        expectNoDifference(gradient.evenlySpaced(3), [.black, .white, .black])
    }

    @Test func evenSpacingStepsLightnessEvenlyWhateverSpaceTheGradientMixesIn() {
        let gradient = ColorGradient(colors: [.black, .white], interpolation: .linear)
        let lightnesses = [6, 1].map { count in gradient.evenlySpaced(count).map(\.oklch.lightness) }
        expectNoDifference(lightnesses.map(\.count), [6, 1])
        #expect(zip(lightnesses.joined(), [0, 0.2, 0.4, 0.6, 0.8, 1, 0.5]).allSatisfy { lightness, expected in abs(lightness - expected) < 0.01 })
        expectNoDifference(gradient.evenlySpaced(-1), [])
    }

    // --- [APPROXIMATION]

    @Test(arguments: [PerceptualColor.Interpolation.oklab, .oklch(.longer), .linear, .encoded(.sRGB)], [PerceptualColor.Interpolation.linear, .encoded(.displayP3)])
    func approximationsStayWithinTheirTolerance(source: PerceptualColor.Interpolation, target: PerceptualColor.Interpolation) throws {
        let gradient = ColorGradient(colors: [Self.blue, Self.coral.withAlpha(0.3), .white], interpolation: source)
        let approximation = gradient.approximated(in: target, maximumDeltaE: 0.01)
        expectNoDifference(approximation.stops.filter { stop in gradient.stops[id: stop.id] != nil }.map(\.id), gradient.stops.map(\.id))
        try (1..<97).forEach { index in
            let location = Double(index) / 97
            let exact = try #require(gradient.color(at: location))
            let sampled = try #require(approximation.color(at: location))
            [PerceptualColor.black, .white].forEach { ground in
                #expect(exact.composited(over: ground).deltaE(to: sampled.composited(over: ground)) < 0.015, "at \(location) over \(ground)")
            }
        }
        expectNoDifference(gradient.approximated(in: source), gradient)
    }

    @Test func approximationsStopAtTheirBudget() {
        let gradient = ColorGradient(colors: [Self.blue, Self.coral, .white], interpolation: .oklch(.longer))
        #expect(gradient.approximated(in: .linear, maximumDeltaE: 1e-6, samplesPerSegment: 4).stops.count == 9)
        #expect(gradient.approximated(in: .linear, maximumDeltaE: 1e-6, samplesPerSegment: 1).stops.count == 3)
        let adjacent = ColorGradient(stops: [.init(color: Self.blue, location: 0.5), .init(color: Self.coral, location: 0.5.nextUp)], interpolation: .oklch(.longer))
        expectNoDifference(adjacent.approximated(in: .linear).stops, adjacent.stops)
    }

    private static let fade = ColorGradient(
        colors: [PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0)), PerceptualColor(gamut: .sRGB, linear: SIMD3(0, 0, 1), alpha: 0)], interpolation: .linear)

    @Test func straightComponentsRevealHiddenBlueThatPremultiplicationExcludes() throws {
        let midpoint = try #require(Self.fade.color(at: 0.5))
        let straight = Self.fade.approximated(in: .linear, premultiplied: false, samplesPerSegment: 1)
        let endpoints = straight.stops.map(\.color)
        try #require(endpoints.count == 2)
        let coverage = (endpoints[0].alpha + endpoints[1].alpha) / 2
        let light = (endpoints[0].linear(.sRGB) + endpoints[1].linear(.sRGB)) * (coverage / 2)
        #expect(isClose(light, SIMD3(0.25, 0, 0.25), within: 1e-12))
        #expect(isClose(light + (1 - coverage), SIMD3(0.75, 0.5, 0.75), within: 1e-12))
        #expect(isClose(midpoint.composited(over: .black).linear(.sRGB), SIMD3(0.5, 0, 0), within: 1e-12))
        #expect(isClose(midpoint.composited(over: .white).linear(.sRGB), SIMD3(1, 0.5, 0.5), within: 1e-12))
    }

    @Test(arguments: [(1, [0, 1]), (2, [0, 0.5, 1]), (3, [0, 0.5, 0.75, 1])] as [(Int, [Double])]) func aStraightChordIsSplitWhereAColorFades(budget: Int, locations: [Double]) {
        let straight = Self.fade.approximated(in: .linear, premultiplied: false, samplesPerSegment: budget)
        expectNoDifference(straight.stops.map(\.location), locations)
        #expect(straight.stops.dropLast().allSatisfy { stop in isClose(stop.color.linear(.sRGB), SIMD3(1, 0, 0), within: 1e-9) })
    }

    enum Failure: Error, Equatable, Codable {
        case projection(Double)
        case chord(Double)
        case emission(Double)
    }

    @Test(arguments: [
        (Failure.projection(0), false), (.projection(1), false), (.projection(0.5), false), (.projection(0.25), false), (.projection(0.75), false), (.chord(0.5), false), (.chord(0.25), false),
        (.chord(0.75), false), (.projection(0.75), true), (.chord(0.75), true), (.emission(0.5), true), (.emission(1), true)
    ]) func aFailureInAnyStepOfASubdivisionEndsItWithThatFailure(failure: Failure, subdivides: Bool) {
        let gradient = ColorGradient(colors: [.black, PerceptualColor(xyz: .one)], interpolation: .linear)
        var stopped = false
        func visit(_ stage: Failure) throws(Failure) {
            #expect(!stopped, "Visited \(stage) after \(failure)")
            stopped = stage == failure
            try (stopped ? Result<Void, Failure>.failure(stage) : .success(())).get()
        }
        #expect(throws: failure) {
            try gradient.sampled(maximumDeltaE: 1e-6, samplesPerSegment: 4) { color throws(Failure) -> (color: PerceptualColor, components: [CGFloat]) in
                try visit(.projection(color.luminance))
                return (color, [])
            } chord: { start, end, ratio throws(Failure) -> PerceptualColor in
                let position = start.location + (end.location - start.location) * ratio
                try visit(.chord(position))
                return subdivides ? .black : PerceptualColor(xyz: SIMD3(repeating: position))
            } emission: { sample throws(Failure) -> Double in
                try visit(.emission(sample.location))
                return sample.location
            }
        }
    }

    // --- [QUARTZ]

    private static func pixels(of gradient: CGGradient) throws -> [SIMD4<Float>] {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let layout = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little)
        let (width, stride) = (101, MemoryLayout<SIMD4<Float>>.stride)
        let context = try #require(unsafe CGContext(data: nil, width: width, height: 1, bitsPerComponent: 32, bytesPerRow: width * stride, space: space, bitmapInfo: layout))
        context.drawLinearGradient(gradient, start: CGPoint(x: 0.5, y: 0), end: CGPoint(x: CGFloat(width) - 0.5, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let bytes = try #require(context.makeImage()?.dataProvider?.data) as Data
        return unsafe bytes.withUnsafeBytes { buffer in (0..<width).map { column in unsafe buffer.loadUnaligned(fromByteOffset: column * stride, as: SIMD4<Float>.self) } }
    }

    @Test(arguments: [([0.0, 1.0], 0.4), ([0.15, 0.8], 0.0)]) func quartzDrawsTheGradientItIsGiven(locations: [Double], alpha: Double) throws {
        let gradient = ColorGradient(stops: [.init(color: Self.blue, location: locations[0]), .init(color: Self.coral.withAlpha(alpha), location: locations[1])], interpolation: .oklab)
        let pixels = try Self.pixels(of: #require(gradient.cgGradient()))
        try pixels.enumerated().forEach { column, pixel in
            let expected = try #require(gradient.color(at: Double(column) / Double(pixels.count - 1)))
            let light = SIMD3(Double(pixel.x), Double(pixel.y), Double(pixel.z))
            let black = PerceptualColor(gamut: .displayP3, linear: light)
            let white = PerceptualColor(gamut: .displayP3, linear: light + (1 - Double(pixel.w)))
            #expect(black.deltaE(to: expected.composited(over: .black)) < 0.01, "column \(column)")
            #expect(white.deltaE(to: expected.composited(over: .white)) < 0.01, "column \(column)")
        }
    }

    @Test(arguments: [
        (CGColorSpace.linearGray as String, true), (CGColorSpace.genericCMYK as String, true), (CGColorSpace.genericXYZ as String, true), (CGColorSpace.itur_2100_PQ as String, true),
        (CGColorSpace.genericLab as String, false)
    ]) func quartzTakesTheModelsAGradientIsDrawnIn(name: String, isDrawn: Bool) throws {
        let space = try #require(CGColorSpace(name: name as CFString))
        let gradients = [ColorGradient(colors: [Self.blue]), ColorGradient(colors: [Self.blue, Self.coral]), ColorGradient()]
        expectNoDifference(gradients.map { gradient in gradient.cgGradient(in: space) != nil }, [isDrawn, isDrawn, false])
    }

    @Test func aProfileOfNoNamedGamutIsDrawnThroughItsOwnTransfer() throws {
        let white: [CGFloat] = [0.95047, 1, 1.08883]
        let (gamma, matrix): ([CGFloat], [CGFloat]) = ([1.8, 1.8, 1.8], [0.4124, 0.2126, 0.0193, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505])
        let profile = try #require(unsafe CGColorSpace(calibratedRGBWhitePoint: white, blackPoint: nil, gamma: gamma, matrix: matrix))
        #expect(Gamut(profile) == nil)
        let gradient = try #require(ColorGradient(colors: [.black, .white], interpolation: .linear).cgGradient(in: profile, samplesPerSegment: 1))
        let middle = try Self.pixels(of: gradient)[50]
        #expect(abs(Double(middle.y) - pow(0.5, 1.8)) < 0.02)
    }

    @Test(arguments: [([1, 1, 1], false), ([1, 1, 1, 1], true), ([1, 1, 1, 1, 1], false), ([1, .nan, 1, 1], false)] as [([CGFloat], Bool)])
    func aRowHoldsOneNumberForEachChannelAndItsOpacity(row: [CGFloat], isWhole: Bool) throws {
        let space = try #require(Gamut.sRGB.colorSpace())
        expectNoDifference(ColorGradient.row(row, in: space) != nil, isWhole)
    }

    @Test(arguments: [0.0, 1]) func quartzGradientsKeepTheHighestHeadroomOfTheirColors(alpha: Double) throws {
        let bright = PerceptualColor(gamut: .displayP3, linear: SIMD3(repeating: 3), alpha: alpha, headroom: 4)
        let gradient = try #require(ColorGradient(colors: [.black, bright], interpolation: .linear).cgGradient())
        expectNoDifference(gradient.contentHeadroom, 4)
    }
}

struct ColorMeshTests {
    private static let handles = ColorMesh.Point.Handles(leading: SIMD2(0.2, 0.5), top: SIMD2(0.5, 0.3), trailing: SIMD2(0.9, 0.5), bottom: SIMD2(0.5, 0.8))

    @Test func rowsRunFromLeftToRightAndIncludeBothEnds() throws {
        let mesh = try #require(ColorMesh(columns: 2, rows: 3) { position in PerceptualColor(xyz: SIMD3(position, 0)) })
        let positions: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 0.5), SIMD2(1, 0.5), SIMD2(0, 1), SIMD2(1, 1)]
        expectNoDifference(mesh.rows, 3)
        expectNoDifference(mesh.points.map(\.position), positions)
        expectNoDifference(mesh.points.map(\.color.xyz), positions.map { position in SIMD3(position, 0) })
    }

    @Test(arguments: [(-2, 3), (0, 2), (1, 3), (2, 1), (Int.max, 2), (2, Int.max), (2, Int.max / MemoryLayout<ColorMesh.Point>.stride / 2 + 1)])
    func invalidDimensionsRefuseTheMeshBeforeRequestingColors(columns: Int, rows: Int) {
        let mesh = ColorMesh(columns: columns, rows: rows) { _ in
            Issue.record("A refused grid requested a color")
            return .black
        }
        expectNoDifference(mesh, nil)
    }

    @Test(arguments: [(6, 6), (1, 6), (0, 0), (-2, 6), (2, 5), (Int.max, 6)]) func meshesNeedAtLeastTwoCompleteRowsAndColumns(columns: Int, count: Int) {
        let points = Array(repeating: ColorMesh.Point(position: .zero, color: .white), count: count)
        expectNoDifference(ColorMesh(columns: columns, points: points), nil)
    }

    @Test(arguments: [false, true]) func editsRespectTheHandleModeOfTheWholeMesh(hasHandles: Bool) throws {
        let point = ColorMesh.Point(position: .zero, color: .black, handles: hasHandles ? Self.handles : nil)
        let points = Array(repeating: point, count: 4)
        var mesh = try #require(ColorMesh(columns: 2, points: points))
        let other = ColorMesh.Point(position: .one, color: .white, handles: hasHandles ? nil : Self.handles)
        expectNoDifference(ColorMesh(columns: 2, points: points.dropLast() + [other]), nil)
        mesh[3] = other
        expectNoDifference(mesh[3], ColorMesh.Point(position: .one, color: .white, handles: point.handles))
        var adjusted = point
        adjusted.handles?.bottom = SIMD2(0.1, 0.9)
        mesh[3] = adjusted
        expectNoDifference(mesh[3], adjusted)
        expectNoDifference(Array(mesh.points.prefix(3)), Array(points.prefix(3)))
    }

    @Test func corruptRowsAreReportedAtThePointsField() throws {
        let bytes = Data(#"{"columns":2,"points":[],"background":{"xyz":[0,0,0],"alpha":0},"smoothsColors":true,"interpolation":"device"}"#.utf8)
        let error = try #require(throws: DecodingError.self) { try JSONDecoder().decode(ColorMesh.self, from: bytes) }
        let path: [String] =
            switch error {
            case .dataCorrupted(let context): context.codingPath.map(\.stringValue)
            default: []
            }
        expectNoDifference(path, ["points"])
    }
}
