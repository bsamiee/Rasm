internal import Algorithms
internal import Color
internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import Testing
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private func color(_ lightness: Double, _ chroma: Double = 0, _ hue: Double? = nil) -> PerceptualColor { PerceptualColor(oklch: .init(lightness: lightness, chroma: chroma, hue: hue)) }

private func ratio(_ ink: PerceptualColor, on paper: PerceptualColor, seenUnder viewing: ViewingConditions) -> Double {
    let luminances = [ink.composited(over: paper), paper].map { layer in
        let linear = viewing.corresponding(layer).linear(.sRGB).clamped(lowerBound: .zero, upperBound: .one)
        return 0.2126 * linear.x + 0.7152 * linear.y + 0.0722 * linear.z + 0.05
    }
    return max(luminances[0], luminances[1]) / min(luminances[0], luminances[1])
}

private func turn(from seed: PerceptualColor, to color: PerceptualColor) -> Double { ((color.oklch.hue ?? .nan) - (seed.oklch.hue ?? .nan)).remainder(dividingBy: 360) }

private func unreadable(in scheme: SolvedColorScheme) -> [String] {
    let text = scheme.configuration.contrast == .increased ? 7.0 : 4.5
    let inks: [(role: SolvedColorScheme.Role, minimum: Double)] = [
        (.primary, 7), (.secondary, text), (.muted, text), (.accent, text), (.success, text), (.warning, text), (.destructive, text), (.info, text), (.disabled, 3), (.controlBorder, 3),
        (.borderFocused, 3), (.borderAccent, 3), (.borderDestructive, 3)
    ]
    let labels: [(role: SolvedColorScheme.Role, fills: [SolvedColorScheme.Role])] = [
        (.primaryForeground, [.primary, .primaryHover, .primaryPressed]), (.accentForeground, [.accent, .accentHover, .accentPressed]),
        (.destructiveForeground, [.destructive, .destructiveHover, .destructivePressed])
    ]
    return SolvedColorScheme.Mode.allCases.flatMap { mode in
        let appearance = scheme[mode]
        let papers = [SolvedColorScheme.Role.canvas, .surface, .panel, .overlay, .raisedSurface].flatMap { ground in
            [appearance[ground]] + [.hover, .pressed, .highlight, .selected, .destructiveSurface, .disabledSurface].map { wash in appearance[wash].composited(over: appearance[ground]) }
        }
        func isUnreadable(_ role: SolvedColorScheme.Role, below minimum: Double, on papers: [PerceptualColor]) -> Bool {
            papers.contains { paper in ratio(appearance[role], on: paper, seenUnder: appearance.viewing) < minimum - 1e-6 }
        }
        let faded = inks.filter { role, minimum in isUnreadable(role, below: minimum, on: papers) }.map(\.role)
        let buried = labels.filter { role, fills in isUnreadable(role, below: text, on: fills.map { fill in appearance[fill] }) }.map(\.role)
        return (faded + buried).map { role in "\(mode) \(role)" }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SolvedColorSchemeTests {
    private static func conditions(white: PerceptualColor = .white) -> ViewingConditions { ViewingConditions(white: white, adapting: 318.31, background: 0.2, surround: 0.2, adaptation: .discounted) }

    private static func isolated(_ change: (inout SolvedColorScheme.Configuration) -> Void) throws -> SolvedColorScheme {
        var configuration = SolvedColorScheme.Configuration(
            seeds: .init(light: .white, dark: .black), viewing: [.light: conditions(), .dark: conditions()],
            policy: .init(contrast: [:], separation: [:], promotion: [], inks: [:], chartContrast: [], statusSeparation: 0))
        change(&configuration)
        return try SolvedColorScheme(configuration, adjusting: [])
    }

    // --- [DERIVATION]

    @Test(arguments: SolvedColorScheme.Variant.allCases, Contrast.Preference.allCases) func everyInkReadsOnEverySurface(variant: SolvedColorScheme.Variant, contrast: Contrast.Preference) throws {
        let scheme = try SolvedColorScheme(.init(variant: variant, contrast: contrast))
        expectNoDifference(unreadable(in: scheme), [])
        expectNoDifference(scheme.light.chart.keys, scheme.dark.chart.keys)
    }

    @Test(arguments: [Gamut.displayP3, .rec2020]) func seedsOnTheGamutBoundaryStayInsideAndReadable(gamut: Gamut) throws {
        let (red, green) = (PerceptualColor(oklch: gamut.cusp(hue: 29.2)), PerceptualColor(oklch: gamut.cusp(hue: 142.5)))
        let scheme = try SolvedColorScheme(.init(seeds: .init(accent: red, success: green, destructive: red), variant: .vibrant, gamut: gamut), adjusting: [.dark])
        expectNoDifference(unreadable(in: scheme), [])
        #expect(SolvedColorScheme.Role.allCases.allSatisfy { role in scheme.light[role].inGamut(gamut) && scheme.dark[role].inGamut(gamut) })
    }

    @Test func aCanvasSeenThroughIsSolvedAsSolidAndKeepsItsOpacityInTheSeeds() throws {
        let scheme = try SolvedColorScheme(.init(seeds: .init(light: color(0.96).withAlpha(0.5), dark: color(0.15).withAlpha(0.25))))
        expectNoDifference(SolvedColorScheme.Mode.allCases.map { mode in scheme[mode][.canvas].alpha }, [1, 1])
        expectNoDifference([scheme.configuration.seeds.light.alpha, scheme.configuration.seeds.dark.alpha], [0.5, 0.25])
    }

    @Test func statedViewingConditionsHoldForTheirModeAlone() throws {
        let night = ViewingConditions(luminance: 20, ambient: 0, background: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.05)))
        let (plain, dimmed) = try (SolvedColorScheme(), SolvedColorScheme(.init(viewing: [.dark: night])))
        expectNoDifference(dimmed.dark.viewing, night)
        expectNoDifference(dimmed.light.viewing, plain.light.viewing)
    }

    @Test(arguments: [("#000", SolvedColorScheme.Mode.dark), ("#fff", .light), ("#00f", .dark), ("#ff0", .light)]) func canvasesWhiteTextReadsOnAreDark(
        canvas: String, mode: SolvedColorScheme.Mode
    ) throws { expectNoDifference(SolvedColorScheme.Mode(canvas: try #require(PerceptualColor(hex: canvas))), mode) }

    // --- [SURFACES]

    @Test func aWashTakesTheHueOfTheInkItsPolicyNames() throws {
        let scheme = try SolvedColorScheme(Self.greenHover)
        #expect(turn(from: scheme.configuration.seeds.success, to: scheme.light[.hover]).magnitude < 1)
    }

    @Test func textReadsOnAWashOfAnotherInk() throws { expectNoDifference(unreadable(in: try SolvedColorScheme(Self.greenHover)), []) }

    @Test func groundsStandAsFarApartAsThePolicyStates() throws {
        var policy = SolvedColorScheme.Policy()
        policy.separation[.surface] = 2
        let scheme = try SolvedColorScheme(.init(policy: policy))
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            let distances = [SolvedColorScheme.Role.canvas, .panel, .overlay, .raisedSurface].map { ground in appearance.viewing.distance(from: appearance[ground], to: appearance[.surface]) }
            #expect(distances.filter { distance in distance < 2 * PerceptualColor.jnd - 1e-6 } == [])
        }
    }

    @Test func borderStrengthRunsFromTheGroundToTheBorderOfAControl() throws {
        var policy = SolvedColorScheme.Policy()
        policy.borderStrength = [.borderSubtle: 0, .border: 1]
        let scheme = try SolvedColorScheme(.init(policy: policy))
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            #expect(appearance[.border].deltaE(to: appearance[.controlBorder]) < 1e-6)
            #expect([SolvedColorScheme.Role.canvas, .surface, .panel, .overlay, .raisedSurface].contains { ground in appearance[ground].deltaE(to: appearance[.borderSubtle]) < 1e-6 })
        }
    }

    @Test(arguments: SolvedColorScheme.Mode.allCases) func scrimsHideTextAndLetTheWindowShow(mode: SolvedColorScheme.Mode) throws {
        let appearance = try SolvedColorScheme()[mode]
        func contrast(under scrim: PerceptualColor) -> Double { appearance.viewing.distance(from: scrim.composited(over: appearance[.canvas]), to: scrim.composited(over: appearance[.primary])) }
        let border = appearance.viewing.distance(from: appearance[.canvas], to: appearance[.controlBorder])
        #expect(contrast(under: appearance[.scrim]) <= border + 1e-6)
        #expect(contrast(under: appearance[.scrim].withAlpha(appearance[.scrim].alpha - 0.01)) > border)
    }

    private static let greenHover: SolvedColorScheme.Configuration = {
        var configuration = SolvedColorScheme.Configuration()
        configuration.policy.inks[.hover] = .success
        return configuration
    }()

    // --- [INKS]

    @Test(arguments: [SolvedColorScheme.Seeds(), .colorBlindSafe], Contrast.Preference.allCases) func statusColorsStayApartForEveryDichromacy(
        seeds: SolvedColorScheme.Seeds, contrast: Contrast.Preference
    ) throws {
        let scheme = try SolvedColorScheme(.init(seeds: seeds, contrast: contrast))
        let roles: [SolvedColorScheme.Role] = [.success, .warning, .destructive, .info]
        let confused = [scheme.light, scheme.dark].flatMap { appearance in
            roles.combinations(ofCount: 2).filter { pair in appearance[pair[0]].isConfusable(with: appearance[pair[1]], minimumDistance: 0.0399) }.map { pair in "\(pair[0]) \(pair[1])" }
        }
        expectNoDifference(confused, [])
    }

    @Test func anAccentTheOtherModeCannotShowTakesAReadableColorNearItsSeed() throws {
        let scheme = try Self.isolated { configuration in
            configuration.seeds.accent = .white
            configuration.policy.contrast[.accent] = Contrast(wcag21: 4.5)
            configuration.viewing[.light] = Self.conditions(white: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.0001)))
        }
        #expect(scheme.dark[.accent].deltaE(to: .white) < 1e-6)
    }

    @Test func anAccentKeepsTheLightOfAWideGamut() throws {
        let red = PerceptualColor(gamut: .rec2020, linear: SIMD3(1, 0, 0))
        let scheme = try Self.isolated { configuration in (configuration.gamut, configuration.seeds.accent) = (.rec2020, red) }
        let drawn = scheme.light[.accent].linear(.sRGB)
        #expect(abs(drawn - SIMD3(1.66049, -0.12455, -0.01815)).max() < 1e-4)
    }

    @Test func aStatusTakesTheRoomBetweenTheColorsBeforeIt() throws {
        let statuses: [SolvedColorScheme.Role] = [.destructive, .success, .warning]
        let scheme = try Self.isolated { configuration in
            (configuration.seeds.destructive, configuration.seeds.success, configuration.seeds.warning) = (.black, .white, .white)
            configuration.policy.contrast = Dictionary(uniqueKeysWithValues: statuses.map { role in (role, Contrast(wcag21: 4.5)) })
            configuration.policy.statusSeparation = 2
        }
        let (warning, others) = (scheme.light[.warning], [scheme.light[.destructive], scheme.light[.success]])
        #expect(ratio(warning, on: scheme.light[.canvas], seenUnder: scheme.light.viewing) >= 4.5)
        #expect(others.allSatisfy { other in Self.leastDistance(warning, other) >= 0.04 })
    }

    @Test(arguments: [(false, 1 / 4.5), (true, 21 / 4.5)]) func aLabelIsMeasuredOnEveryStateOfItsFill(isHoverDark: Bool, margin: Double) {
        let solved = PerceptualColor.black.fillStates(
            Contrast(wcag21: 4.5), foreground: .black, canvas: .white, label: .white, in: .sRGB, step: { role, _ in role == .hover && !isHoverDark ? .white : .black })
        #expect(abs(solved.label.margin - margin) < 1e-6)
        expectNoDifference([solved.label.color, solved.hover, solved.pressed], [.white, isHoverDark ? .black : .white, .black])
        let free = PerceptualColor.black.fillStates(Contrast(), foreground: .black, canvas: .white, in: .sRGB, step: { _, _ in .white })
        expectNoDifference(free.label.color, .white)
    }

    private static func leastDistance(_ first: PerceptualColor, _ second: PerceptualColor) -> Double {
        ColorDeficiency.dichromacies.map { deficiency in deficiency.simulate(first).deltaE(to: deficiency.simulate(second)) }.reduce(first.deltaE(to: second), min)
    }

    // --- [CHARTS]

    @Test func eachChartColorTurnsTheHueOfTheAccentAsFarAsThePolicyStates() throws {
        let scheme = try SolvedColorScheme(.init(policy: .init(chartHueTurn: 100)))
        let turns = scheme.light.chart.map { index, color in (turn(from: scheme.configuration.seeds.accent, to: color) - 100 * Double(index)).remainder(dividingBy: 360) }
        try #require(turns.count > 1)
        #expect(turns.filter { excess in !(excess.magnitude < 1) } == [])
    }

    @Test func chartColorsStayApartForEveryKindOfSight() throws {
        var policy = SolvedColorScheme.Policy()
        policy.chartSeparation = 5
        let scheme = try SolvedColorScheme(.init(policy: policy))
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let colors = scheme[mode].chart.values.elements
            #expect(colors.count > 2)
            let sights = [colors] + ColorDeficiency.dichromacies.map { deficiency in colors.map(deficiency.simulate) }
            let distances = sights.flatMap { seen in seen.indices.flatMap { index in seen[..<index].map { other in other.deltaE(to: seen[index]) } } }
            #expect(distances.filter { distance in distance < 5 * PerceptualColor.jnd } == [])
        }
    }

    @Test func theInksOfAChartLieExactlyAtTheirRatioFromTheNearestGround() throws {
        let ratios = [7.0, 4.5, 3]
        let scheme = try Self.isolated { configuration in
            (configuration.variant, configuration.policy.chartContrast, configuration.policy.chartCandidateLimit) = (.monochrome, ratios.map { ratio in Contrast(wcag21: ratio) }, ratios.count)
            (configuration.policy.chartHueTurn, configuration.policy.chartSeparation) = (0, 0.01)
        }
        try SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            let papers = [SolvedColorScheme.Role.canvas, .surface, .panel, .overlay, .raisedSurface].map { role in appearance[role] }
            let measured = try ratios.indices.map { key in
                let ink = try #require(appearance.chart[key])
                return papers.map { paper in ratio(ink, on: paper, seenUnder: appearance.viewing) }.min() ?? 0
            }
            #expect(zip(measured, ratios).allSatisfy { measured, ratio in abs(measured - ratio) < 1e-3 }, "\(mode) \(measured)")
        }
    }

    @Test(arguments: [
        (Contrast.Preference.standard, [Contrast(wcag21: 7), Contrast(wcag21: 4.5), Contrast(wcag21: 3)], [0, 1, 2]),
        (.increased, [Contrast(wcag21: 7), Contrast(wcag21: 7, apca: 0), Contrast(wcag21: 3), Contrast(wcag21: 4.5)], [0, 2, 3])
    ]) func aChartSkipsTheLevelThatRepeatsAnEarlierTone(contrast: Contrast.Preference, levels: [Contrast], keys: [Int]) throws {
        let scheme = try Self.isolated { configuration in
            (configuration.variant, configuration.contrast) = (.monochrome, contrast)
            (configuration.policy.chartContrast, configuration.policy.chartCandidateLimit) = (levels, levels.count)
            (configuration.policy.chartHueTurn, configuration.policy.chartSeparation) = (0, 0.01)
        }
        expectNoDifference(SolvedColorScheme.Mode.allCases.map { mode in Array(scheme[mode].chart.keys) }, [keys, keys])
        expectNoDifference([scheme.light.sequential.count, scheme.light.diverging.count], [levels.count, 2 * levels.count + 1])
    }

    // --- [VERIFICATION]

    @Test(
        arguments: [(moved: SolvedColorScheme.Mode.light, kept: SolvedColorScheme.Mode.dark, light: 0.62, dark: 0.15), (moved: .dark, kept: .light, light: 1, dark: 0.38)], Contrast.Preference.allCases
    ) func monochromeRecoversFromMidGrayCanvases(canvas: (moved: SolvedColorScheme.Mode, kept: SolvedColorScheme.Mode, light: Double, dark: Double), contrast: Contrast.Preference) throws {
        let seeds = SolvedColorScheme.Seeds(light: color(canvas.light, 0.12, 210), dark: color(canvas.dark, 0.12, 30), accent: color(0.5, 0.22, 340))
        let scheme = try SolvedColorScheme(.init(seeds: seeds, variant: .monochrome, contrast: contrast), adjusting: [canvas.moved])
        expectNoDifference(unreadable(in: scheme), [])
        #expect(SolvedColorScheme.Role.allCases.allSatisfy { role in scheme[canvas.moved][role].oklch.chroma <= 5e-3 })
        expectNoDifference(scheme.configuration.seeds[canvas: canvas.kept], seeds[canvas: canvas.kept])
    }

    @Test(arguments: Contrast.Preference.allCases) func infeasibleCanvasesMoveTogetherAndKeepOtherSeeds(contrast: Contrast.Preference) throws {
        let seeds = SolvedColorScheme.Seeds(light: color(0.52), dark: color(0.49), accent: color(0.56, 0.1, 95))
        let configuration = SolvedColorScheme.Configuration(seeds: seeds, variant: .monochrome, contrast: contrast)
        #expect(throws: ColorError.self) { try SolvedColorScheme(configuration, adjusting: []) }
        #expect(throws: ColorError.self) { try SolvedColorScheme(configuration, adjusting: [.light]) }
        let solved = try SolvedColorScheme(configuration).configuration.seeds
        #expect(solved.light.luminance > seeds.light.luminance && solved.dark.luminance < seeds.dark.luminance)
        expectNoDifference(solved.accent, seeds.accent)
    }

    @Test func aDistanceShortByRoundingAloneStillCounts() {
        let minimum = 0.02 + 1e-9
        expectNoDifference([isDistinct(0.02, by: minimum), isDistinct(0.02, by: minimum.nextUp.nextUp)], [true, false])
    }

    @Test(arguments: [(SolvedColorScheme.Variant.fidelity, 100, 6), (.monochrome, 100, 0), (.fidelity, 0, 0)] as [(SolvedColorScheme.Variant, Double, Int)])
    func statusColorsTooCloseAreNamedPairByPair(variant: SolvedColorScheme.Variant, separation: Double, pairs: Int) throws {
        let statuses: [SolvedColorScheme.Role] = [.destructive, .success, .warning, .info]
        let scheme = try Self.isolated { configuration in
            configuration.seeds = .init(light: .white, dark: .black, success: .white, warning: .white, destructive: .white, info: .white)
            configuration.variant = variant
            configuration.policy.contrast = Dictionary(uniqueKeysWithValues: statuses.map { role in (role, Contrast(wcag21: 1)) })
            configuration.policy.statusSeparation = separation
        }
        #expect(SolvedColorScheme.Mode.allCases.allSatisfy { mode in statuses.allSatisfy { role in scheme[mode][role].deltaE(to: .white) < 1e-6 } })
        expectNoDifference(SolvedColorScheme.Mode.allCases.map { mode in scheme.statusFindings.count { finding in finding.mode == mode } }, [pairs, pairs])
    }

    @Test func aRatioNoInkReachesIsNamedOnEveryLayerOfBothModes() throws {
        let configuration = SolvedColorScheme.Configuration(policy: .init(contrast: [.primary: Contrast(wcag21: 22)]))
        let error = try #require(#expect(throws: ColorError.self) { try SolvedColorScheme(configuration, adjusting: []) })
        let findings: [SolvedColorScheme.Finding] =
            switch error {
            case .unverified(let findings): findings
            case .invalidHex: []
            }
        let layers = findings.compactMap { finding -> String? in
            switch (finding.target, finding.shortfall) {
            case (.role(.primary), .contrast(let layers, _, _, _)): "\(finding.mode) \(layers.map(\.rawValue).joined(separator: " "))"
            default: nil
            }
        }
        expectNoDifference([layers.count, Set(layers).count], [70, 70])
    }

    @Test func refusedSchemesNameEveryShortfallWorstFirst() throws {
        let error = try #require(#expect(throws: ColorError.self) { try SolvedColorScheme(.init(distinction: 1)) })
        let findings: [SolvedColorScheme.Finding] =
            switch error {
            case .unverified(let findings): findings
            case .invalidHex: []
            }
        let shares = findings.map { finding in
            switch finding.shortfall {
            case .contrast(_, _, let measured, let minimum), .distinction(_, let measured, let minimum): measured / minimum
            case .gamut(_, let excess): 1 / (1 + excess)
            }
        }
        #expect(Set(findings.lazy.map(\.target)).count > 1)
        #expect(shares.allSatisfy { share in share < 1 })
        #expect(shares.adjacentPairs().allSatisfy { worse, better in worse <= better })
    }
}
