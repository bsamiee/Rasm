internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Color

// --- [FIXTURES] ------------------------------------------------------------------------

private let roundTripSeeds: [SIMD3<Double>] = [SIMD3(0.0, 0.0, 0.0), SIMD3(1.0, 1.0, 1.0), SIMD3(0.85, 0.25, 0.15), SIMD3(0.12, 0.68, 0.44), SIMD3(0.18, 0.36, 0.92)]

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorSpaceTests {
    @Test(arguments: ColorGamut.d65Gamuts) func gamutRoundTripsPreserveLinearRGBAndXYZ(gamut: ColorGamut) {
        roundTripSeeds.forEach { sample in
            let color = PerceptualColor(gamut: gamut, linear: sample, alpha: 0.75)
            let recovered = color.linear(gamut)
            let rebuiltFromLab = PerceptualColor(oklab: color.oklab, alpha: 0.75)
            let rebuiltFromLCH = PerceptualColor(oklch: color.oklch)
            let rgbMatches = abs(recovered.x - sample.x) < 1e-6 && abs(recovered.y - sample.y) < 1e-6 && abs(recovered.z - sample.z) < 1e-6
            let labMatches = abs(rebuiltFromLab.xyz.x - color.xyz.x) < 1e-5 && abs(rebuiltFromLab.xyz.y - color.xyz.y) < 1e-5 && abs(rebuiltFromLab.xyz.z - color.xyz.z) < 1e-5
            let lchMatches = abs(rebuiltFromLCH.xyz.x - color.xyz.x) < 1e-5 && abs(rebuiltFromLCH.xyz.y - color.xyz.y) < 1e-5 && abs(rebuiltFromLCH.xyz.z - color.xyz.z) < 1e-5

            #expect(rgbMatches)
            #expect(labMatches)
            #expect(lchMatches)
        }
    }

    @Test func achromaticColorsHavePowerlessHueAndHexRoundTrip() {
        let gray = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.5, 0.5, 0.5))
        let isNeutral = gray.oklch.hue == nil && gray.oklch.chroma == 0
        let blackHex = PerceptualColor.black.hexString == "#000000"
        let whiteHex = PerceptualColor.white.hexString == "#ffffff"
        let redMatches = PerceptualColor(hex: "#c0392b")?.hexString == "#c0392b"
        let alphaMatches = PerceptualColor(hex: "#33669980")?.hexString == "#33669980"
        let rejectsInvalid = PerceptualColor(hex: "not-hex") == nil

        #expect(isNeutral)
        #expect(blackHex)
        #expect(whiteHex)
        #expect(redMatches)
        #expect(alphaMatches)
        #expect(rejectsInvalid)
    }

    @Test func neutralColorCanAcquireHueAndChroma() throws {
        let neutral = PerceptualColor(oklchLightness: 0.6, chroma: 0, hue: nil, alpha: 0.75)
        let colored = neutral.withOKLCH(chroma: { _ in 0.08 }, hue: { _ in 120 }, in: .sRGB)
        let hue = try #require(colored.oklch.hue)

        let hueClose = abs(hue - 120) < 1e-3
        let chromaClose = abs(colored.oklch.chroma - 0.08) < 1e-5
        #expect(hueClose)
        #expect(chromaClose)
        expectNoDifference(colored.alpha, neutral.alpha)
        expectNoDifference(colored.withOKLCH(chroma: { _ in 0 }).oklch.hue, nil)
        expectNoDifference(colored.withOKLCH(hue: { _ in nil }).oklch.hue, nil)
    }

    @Test func unconstrainedHueInterpolationPreservesExplicitTurns() throws {
        let hue = try #require(interpolateHue(-30, 690, ratio: 0.25, mode: .unconstrained))
        let matchesTurn = abs(hue - 150) < 1e-8
        #expect(matchesTurn)
    }

    @Test func linearSRGBRelativeLuminanceUsesWCAGWeights() {
        let redWeight = abs(PerceptualColor.relativeLuminance(linearSRGB: SIMD3(1, 0, 0)) - 0.2126) < 1e-9
        let greenWeight = abs(PerceptualColor.relativeLuminance(linearSRGB: SIMD3(0, 1, 0)) - 0.7152) < 1e-9
        let blueWeight = abs(PerceptualColor.relativeLuminance(linearSRGB: SIMD3(0, 0, 1)) - 0.0722) < 1e-9
        let prefersLightBelowThreshold = PerceptualColor.prefersLightForeground(linearSRGB: SIMD3(repeating: 0.178))
        let prefersLightAboveThreshold = PerceptualColor.prefersLightForeground(linearSRGB: SIMD3(repeating: 0.180))
        #expect(redWeight)
        #expect(greenWeight)
        #expect(blueWeight)
        #expect(prefersLightBelowThreshold)
        #expect(!prefersLightAboveThreshold)
    }

    @Test(arguments: ColorGamut.allCases, [0.0, 29.2, 60.0, 109.8, 142.5, 195.0, 264.0, 328.0, 359.9]) func analyticalCuspStaysOnGamutBoundary(gamut: ColorGamut, hue: Double) {
        let cusp = gamut.findCuspOKLCH(hueDegrees: hue)
        let boundary = PerceptualColor(oklchLightness: cusp.lightness, chroma: cusp.chroma, hue: hue)
        let outside = PerceptualColor(oklchLightness: cusp.lightness, chroma: cusp.chroma + 0.01, hue: hue)
        let maxAtCusp = gamut.maximumChroma(lightness: cusp.lightness, hueDegrees: hue)
        let hasValidCusp = cusp.lightness > 0.0 && cusp.lightness < 1.0 && cusp.chroma > 0.05
        let boundaryInside = boundary.inGamut(gamut, epsilon: 1e-4)
        let outsideRejected = !outside.inGamut(gamut, epsilon: 1e-5)
        let maxMatchesCusp = abs(maxAtCusp - cusp.chroma) < 2e-3

        #expect(hasValidCusp)
        #expect(boundaryInside)
        #expect(outsideRejected)
        #expect(maxMatchesCusp)
    }

    @Test func gamutMappingClampsWideP3PrimaryIntoSRGBAndTranslucentSightRoundTrips() {
        let p3Red = PerceptualColor(gamut: .displayP3, linear: SIMD3(1.0, 0.0, 0.0), alpha: 0.8)
        let mapped = p3Red.gamutMapped(to: .sRGB)
        let translucent = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.5, 0.8), alpha: 0.5)
        let sight = ViewingConditions.srgb.sight
        let recovered = sight.unseen(sight.seen(translucent))
        let mappedInSRGB = mapped.inGamut(.sRGB, epsilon: 1e-6)
        let alphaPreserved = abs(mapped.alpha - 0.8) < 1e-6
        let sightRoundTripsTranslucent =
            abs(recovered.xyz.x - translucent.xyz.x) < 1e-4 && abs(recovered.xyz.y - translucent.xyz.y) < 1e-4 && abs(recovered.xyz.z - translucent.xyz.z) < 1e-4
            && abs(recovered.alpha - translucent.alpha) < 1e-4

        #expect(mappedInSRGB)
        #expect(alphaPreserved)
        #expect(sightRoundTripsTranslucent)
    }

    @Test func wcag21AndApcaMatchSpecificationOraclesAndSolverPromotesContrast() throws {
        let wcagMax = try #require(PerceptualColor.white.contrast(against: .black, algorithm: .wcag21))
        let wcagMin = try #require(PerceptualColor.black.contrast(against: .black, algorithm: .wcag21))
        let apcaDarkOnLight = try #require(PerceptualColor.black.contrast(against: .white, algorithm: .apca))
        let apcaLightOnDark = try #require(PerceptualColor.white.contrast(against: .black, algorithm: .apca))
        let midGray = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.5, 0.5, 0.5))
        let apcaMidOnWhite = try #require(midGray.contrast(against: .white, algorithm: .apca))
        let weakInk = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.45, 0.45, 0.5))
        let solvedBody = weakInk.withContrast(against: [.white], requirement: .body)
        let maxValid = abs(wcagMax - 21.0) < 1e-3
        let minValid = abs(wcagMin - 1.0) < 1e-6
        let apcaDarkValid = apcaDarkOnLight > 105.0
        let apcaLightValid = apcaLightOnDark < -105.0
        let apcaMidValid = abs(apcaMidOnWhite - 67.187) < 0.2
        let meetsBody = solvedBody.color.meetsMinimum(against: [.white], requirement: .body)

        #expect(maxValid)
        #expect(minValid)
        #expect(apcaDarkValid)
        #expect(apcaLightValid)
        #expect(apcaMidValid)
        #expect(meetsBody)
    }

    @Test func contrastRequiresAnOpaqueBackdropAndCompositesBothLayersInLinearLight() throws {
        let ink = PerceptualColor.black.withAlpha(0.8)
        let paper = PerceptualColor.white.withAlpha(0.5)
        let unbacked = ink.contrast(against: paper)
        let translucentlyBacked = ink.contrast(against: paper, backing: .black.withAlpha(0.5))
        expectNoDifference(unbacked, nil)
        expectNoDifference(translucentlyBacked, nil)

        let overBlack = try #require(ink.contrast(against: paper, backing: .black))
        let overWhite = try #require(ink.contrast(against: paper, backing: .white))
        #expect(abs(overBlack - 11.0 / 3.0) < 1e-6)
        #expect(abs(overWhite - 4.2) < 1e-6)
    }

    @Test(arguments: ColorDifferenceMethod.allCases) func colorDifferencesAreSymmetricAndZeroOnIdentity(method: ColorDifferenceMethod) {
        let cobalt = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.15, 0.35, 0.90))
        let amber = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.92, 0.58, 0.10))
        let selfDelta = cobalt.deltaE(to: cobalt, method: method)
        let ab = cobalt.deltaE(to: amber, method: method)
        let ba = amber.deltaE(to: cobalt, method: method)
        let zeroOnSelf = selfDelta == 0.0
        let symmetric = abs(ab - ba) < 1e-9
        let positive = ab > 0.0

        #expect(zeroOnSelf)
        #expect(symmetric)
        #expect(positive)
    }

    @Test(arguments: CAMModel.allCases) func camModelsRoundTripColorsAndVeilingSightReducesContrast(model: CAMModel) throws {
        let clearConditions = ViewingConditions(white: .white, adapting: 40.0, background: 0.2, surround: 0.69, glare: 0.01)
        let veiledConditions = ViewingConditions(white: .white, adapting: 40.0, background: 0.2, surround: 0.69, glare: 0.25)
        let color = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.24, 0.56, 0.88))
        let correlates = clearConditions.correlates(of: color, model: model)
        let roundTripped = clearConditions.color(from: CAMInput(j: correlates.j, m: correlates.m, h: correlates.h), model: model)
        let difference = clearConditions.difference(color, roundTripped)
        let clear = SightModel(conditions: clearConditions)
        let veiled = SightModel(conditions: veiledConditions)
        let clearContrast = try #require(PerceptualColor.black.contrast(against: .white, algorithm: .wcag21, view: clear.view))
        let veiledContrast = try #require(PerceptualColor.black.contrast(against: .white, algorithm: .wcag21, view: veiled.view))
        let roundTripClose = difference < 0.5
        let glareReducesContrast = veiledContrast < clearContrast && veiledContrast > 1.0

        #expect(roundTripClose)
        #expect(glareReducesContrast)
    }

    @Test(arguments: CAMModel.allCases) func viewingConditionsPreserveSerializedShapeAndCorrelates(model: CAMModel) throws {
        let original = ViewingConditions(white: PerceptualColor(xyz: SIMD3(0.95, 1.0, 1.09)), adapting: 40, background: 0.2, surround: 0.69, glare: 0.025, adaptation: .discounted)
        let legacyJSON = Data(#"{"white":{"xyz":[0.95,1,1.09],"alpha":1},"adapting":40,"background":0.2,"surround":0.69,"glare":0.025,"adaptation":"discounted"}"#.utf8)
        let legacy = try JSONDecoder().decode(ViewingConditions.self, from: legacyJSON)
        let restored = try JSONDecoder().decode(ViewingConditions.self, from: JSONEncoder().encode(original))
        let color = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.24, 0.56, 0.88))

        expectNoDifference(Set([original, restored, legacy]).count, 1)
        expectNoDifference(restored.correlates(of: color, model: model), original.correlates(of: color, model: model))
        expectNoDifference(legacy.correlates(of: color, model: model), original.correlates(of: color, model: model))
    }

    @Test func deficiencyDetectsRedGreenConfusionCoversAllModesAndSeparatesBlueAmberPairs() {
        let red = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.80, 0.14, 0.14))
        let green = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.18, 0.62, 0.16))
        let blue = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.08, 0.35, 0.85))
        let amber = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.92, 0.62, 0.08))
        let protan = ColorDeficiency.dichromacy(cone: .l)
        let tritan = ColorDeficiency.dichromacy(cone: .s)
        let zeroAnomaly = ColorDeficiency.anomaly(cone: .m, severity: 0.0).simulate(red)
        let fullTritanomaly = ColorDeficiency.anomaly(cone: .s, severity: 1.0).simulate(blue)
        let mono = ColorDeficiency.monochromacy.simulate(amber)
        let translucent = red.withAlpha(0.42)
        let redGreenConfused = ColorDeficiency.isConfusable(red, green, minimumDistance: 0.25)
        let blueAmberDistinct = !ColorDeficiency.isConfusable(blue, amber, minimumDistance: 0.05)
        let zeroMatchesOriginal = zeroAnomaly.deltaE(to: red, method: .ok) < 1e-6
        let tritanMatchesDichromacy = fullTritanomaly.deltaE(to: tritan.simulate(blue), method: .ok) < 1e-6
        let monoIsAchromatic = mono.oklch.chroma <= 1e-5 && abs(mono.luminance - amber.luminance) < 1e-6

        #expect(redGreenConfused)
        #expect(blueAmberDistinct)
        #expect(zeroMatchesOriginal)
        #expect(tritanMatchesDichromacy)
        #expect(monoIsAchromatic)
        expectNoDifference(protan.simulate(translucent).alpha, translucent.alpha)
        expectNoDifference(protan.daltonize(translucent).alpha, translucent.alpha)
    }

    @Test func gradientSortsStopsInterpolatesMutatesByIDAndEncodesCleanly() throws {
        let blue = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.1, 0.3, 0.9))
        let coral = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.95, 0.35, 0.25))
        let mint = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.2, 0.85, 0.6))
        let firstID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
        var gradient = ColorGradient(
            stops: [.init(color: coral, location: 1.0, id: secondID), .init(color: blue, location: 0.0, id: firstID)], geometry: .linear(angleDegrees: 45), interpolation: .oklab)
        let encoded = try JSONEncoder().encode(gradient)
        let decoded = try JSONDecoder().decode(ColorGradient.self, from: encoded)
        let cg = gradient.cgGradient()
        let mid = gradient.color(at: 0.5)
        let avg = gradient.approximateAverageColor()
        let firstAtZero = gradient.stops.first?.location == 0.0
        let lastAtOne = gradient.stops.last?.location == 1.0
        let startMatches = (gradient.color(at: -0.5)?.deltaE(to: blue) ?? 1.0) < 1e-5
        let endMatches = (gradient.color(at: 1.5)?.deltaE(to: coral) ?? 1.0) < 1e-5
        let midCloseToAvg = (mid.flatMap { center in avg.map { average in center.deltaE(to: average) < 0.05 } }) == true
        let cgCreated = cg != nil

        let first = try #require(gradient[id: firstID])
        gradient[id: firstID] = first.withColor(mint).withLocation(0.25)
        let updated = try #require(gradient[id: firstID])
        expectNoDifference(updated.id, firstID)
        expectNoDifference(updated.color, mint)
        expectNoDifference(updated.location, 0.25)
        expectNoDifference(updated.withLocation(-1).location, 0)
        expectNoDifference(updated.withLocation(2).location, 1)
        gradient[id: firstID] = nil
        let removedStop = gradient[id: firstID] == nil && gradient.stops.count == 1
        expectNoDifference(
            decoded,
            ColorGradient(stops: [.init(color: blue, location: 0.0, id: firstID), .init(color: coral, location: 1.0, id: secondID)], geometry: .linear(angleDegrees: 45), interpolation: .oklab))
        #expect(firstAtZero)
        #expect(lastAtOne)
        #expect(startMatches)
        #expect(endMatches)
        #expect(midCloseToAvg)
        #expect(cgCreated)
        #expect(removedStop)
    }

    @Test func meshGridValidatesDimensionsPointCountAndDecoding() throws {
        let grid = try #require(MeshGrid.uniform(rows: 3, columns: 2, color: .white))
        expectNoDifference(grid.points.map(\.position), [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 0.5), SIMD2(1, 0.5), SIMD2(0, 1), SIMD2(1, 1)])
        #expect(grid.points.allSatisfy { point in point.color == .white })
        expectNoDifference(MeshGrid(rows: 1, columns: 6, points: grid.points), nil)
        expectNoDifference(MeshGrid(rows: 3, columns: 2, points: Array(grid.points.dropLast())), nil)
        expectNoDifference(MeshGrid(rows: Int.max, columns: 2, points: []), nil)
        expectNoDifference(MeshGrid.uniform(rows: Int.max, columns: 2, color: .white), nil)
        let decoded = try JSONDecoder().decode(MeshGrid.self, from: JSONEncoder().encode(grid))
        expectNoDifference(decoded, grid)

        let error = #expect(throws: DecodingError.self) { try JSONDecoder().decode(MeshGrid.self, from: Data(#"{"rows":2,"columns":2,"points":[]}"#.utf8)) }
        switch error {
        case .dataCorrupted(let context): expectNoDifference(context.codingPath.last?.stringValue, "points")
        default: Issue.record("Expected corrupt mesh geometry")
        }
    }
}
