internal import Algorithms
internal import Color
internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import Testing
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private func color(_ lightness: Double, _ chroma: Double = 0, _ hue: Double? = nil) -> PerceptualColor { PerceptualColor(oklch: .init(lightness: lightness, chroma: chroma, hue: hue)) }

private let grounds: [SolvedColorScheme.Role] = [.canvas, .surface, .panel, .overlay, .raisedSurface]
private let washes: [SolvedColorScheme.Role] = [.hover, .pressed, .highlight, .selected, .destructiveSurface, .disabledSurface]
private let statuses: [SolvedColorScheme.Role] = [.destructive, .success, .warning, .info]

private func over(_ ink: PerceptualColor, _ paper: PerceptualColor) -> PerceptualColor { PerceptualColor(xyz: paper.xyz + (ink.xyz - paper.xyz) * ink.alpha) }

private func viewed(_ color: PerceptualColor, under viewing: ViewingConditions) -> SIMD3<Double> {
    let veiled = (color.linear(.sRGB) + viewing.glare) / (1 + viewing.glare)
    return (veiled * 1.01 - 0.01).clamped(lowerBound: .zero, upperBound: .one)
}

private func luminance(_ color: PerceptualColor, under viewing: ViewingConditions) -> Double {
    let linear = viewed(color, under: viewing)
    return 0.2126 * linear.x + 0.7152 * linear.y + 0.0722 * linear.z
}

private func ratio(_ ink: PerceptualColor, on paper: PerceptualColor, seenUnder viewing: ViewingConditions) -> Double {
    let foreground = luminance(over(ink, paper), under: viewing) + 0.05
    let background = luminance(paper, under: viewing) + 0.05
    return max(foreground, background) / min(foreground, background)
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
        let papers = grounds.flatMap { ground in [appearance[ground]] + washes.map { wash in over(appearance[wash], appearance[ground]) } }
        func failure(_ role: SolvedColorScheme.Role, below minimum: Double, on papers: [PerceptualColor]) -> String? {
            let ink = appearance[role]
            return papers.allSatisfy { ratio(ink, on: $0, seenUnder: appearance.viewing) >= minimum - 1e-6 } ? nil : "\(mode) \(role)"
        }
        return inks.compactMap { role, minimum in failure(role, below: minimum, on: papers) } + labels.compactMap { role, fills in failure(role, below: text, on: fills.map { appearance[$0] }) }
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
        SolvedColorScheme.Mode.allCases.forEach { mode in #expect(SolvedColorScheme.Role.allCases.filter { role in !scheme[mode][role].inGamut(gamut) } == [], "\(mode)") }
    }

    @Test func aCanvasSeenThroughIsSolvedAsSolidAndKeepsItsOpacityInTheSeeds() throws {
        let scheme = try SolvedColorScheme(.init(seeds: .init(light: color(0.96).withAlpha(0.5), dark: color(0.15).withAlpha(0.25))))
        expectNoDifference(SolvedColorScheme.Mode.allCases.map { mode in scheme[mode][.canvas].alpha }, [1, 1])
        expectNoDifference([scheme.configuration.seeds.light.alpha, scheme.configuration.seeds.dark.alpha], [0.5, 0.25])
    }

    @Test func statedViewingConditionsHoldForTheirModeAlone() throws {
        let night = ViewingConditions(luminance: 20, ambient: 0, background: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.05)))
        let dimmed = try SolvedColorScheme(.init(viewing: [.dark: night]))
        expectNoDifference(dimmed.dark.viewing, night)
        expectNoDifference(dimmed.light.viewing, SolvedColorScheme.default.light.viewing)
        expectNoDifference(unreadable(in: dimmed), [])
    }

    @Test func limitingWashAndLabelKeepOppositeAPCAPolarities() throws {
        let appearance = SolvedColorScheme.default.dark
        func response(_ color: PerceptualColor) -> Double {
            let rgb = viewed(color, under: appearance.viewing)
            func channel(_ light: Double) -> Double {
                let signal = light <= 0.0031308 ? 12.92 * light : 1.055 * pow(light, 1 / 2.4) - 0.055
                return pow(signal, 2.4)
            }
            let y = 0.2126729 * channel(rgb.x) + 0.7151522 * channel(rgb.y) + 0.0721750 * channel(rgb.z)
            return y + pow(max(0, 0.022 - y), 1.414)
        }
        let papers = product(grounds, washes).map { ground, wash in over(appearance[wash], appearance[ground]) }
        let wash = try #require(papers.max { lhs, rhs in response(lhs) < response(rhs) })
        let fills = [appearance[.primary], appearance[.primaryHover], appearance[.primaryPressed]]
        let fill = try #require(fills.min { lhs, rhs in response(lhs) < response(rhs) })
        let expectedInk = 114 * (pow(response(wash), 0.65) - pow(response(appearance[.primary]), 0.62)) + 2.7
        let expectedLabel = 114 * (pow(response(fill), 0.56) - pow(response(appearance[.primaryForeground]), 0.57)) - 2.7
        let ink = try #require(appearance[.primary].contrast(against: wash, algorithm: .apca, view: appearance.viewing.corresponding))
        let label = try #require(appearance[.primaryForeground].contrast(against: fill, algorithm: .apca, view: appearance.viewing.corresponding))
        #expect(abs(ink - expectedInk) < 1e-5)
        #expect(abs(label - expectedLabel) < 1e-5)
        #expect(ink <= -75 + 1e-6)
        #expect(label >= 60 - 1e-6)
    }

    @Test(arguments: [("#000", SolvedColorScheme.Mode.dark), ("#fff", .light), ("#00f", .dark), ("#ff0", .light)]) func canvasesWhiteTextReadsOnAreDark(
        canvas: String, mode: SolvedColorScheme.Mode
    ) throws { expectNoDifference(SolvedColorScheme.Mode(canvas: try #require(PerceptualColor(hex: canvas))), mode) }

    // --- [SURFACES]

    @Test func aWashTakesItsAssignedHueAndKeepsTextReadable() throws {
        var configuration = SolvedColorScheme.Configuration()
        configuration.policy.inks[.hover] = .success
        let scheme = try SolvedColorScheme(configuration)
        #expect(turn(from: scheme.configuration.seeds.success, to: scheme.light[.hover]).magnitude < 1)
        expectNoDifference(unreadable(in: scheme), [])
    }

    @Test func groundsStandAsFarApartAsThePolicyStates() throws {
        var policy = SolvedColorScheme.Policy()
        policy.separation[.surface] = 2
        let scheme = try SolvedColorScheme(.init(policy: policy))
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            grounds.filter { $0 != .surface }.forEach { ground in
                #expect(appearance.viewing.distance(from: appearance[ground], to: appearance[.surface]) >= 2 * PerceptualColor.jnd - 1e-6, "\(mode) \(ground)")
            }
        }
    }

    @Test func borderStrengthRunsFromTheGroundToTheBorderOfAControl() throws {
        var policy = SolvedColorScheme.Policy()
        policy.borderStrength = [.borderSubtle: 0, .border: 1]
        let scheme = try SolvedColorScheme(.init(policy: policy))
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            #expect(appearance[.border].deltaE(to: appearance[.controlBorder]) < 1e-6)
            #expect(grounds.contains { ground in appearance[ground].deltaE(to: appearance[.borderSubtle]) < 1e-6 })
        }
    }

    @Test(arguments: SolvedColorScheme.Mode.allCases) func scrimsHideTextAndLetTheWindowShow(mode: SolvedColorScheme.Mode) {
        let appearance = SolvedColorScheme.default[mode]
        func contrast(under scrim: PerceptualColor) -> Double { appearance.viewing.distance(from: scrim.composited(over: appearance[.canvas]), to: scrim.composited(over: appearance[.primary])) }
        let border = appearance.viewing.distance(from: appearance[.canvas], to: appearance[.controlBorder])
        #expect(contrast(under: appearance[.scrim]) <= border + 1e-6)
        #expect(contrast(under: appearance[.scrim].withAlpha(appearance[.scrim].alpha - 0.01)) > border)
    }

    // --- [INKS]

    @Test(arguments: [SolvedColorScheme.Seeds(), .colorBlindSafe], Contrast.Preference.allCases) func statusColorsStayApartForEveryDichromacy(
        seeds: SolvedColorScheme.Seeds, contrast: Contrast.Preference
    ) throws {
        let scheme = try SolvedColorScheme(.init(seeds: seeds, contrast: contrast))
        SolvedColorScheme.Mode.allCases.forEach { mode in
            statuses.combinations(ofCount: 2).forEach { pair in #expect(!scheme[mode][pair[0]].isConfusable(with: scheme[mode][pair[1]], minimumDistance: 0.0399), "\(mode) \(pair)") }
        }
    }

    @Test func anAccentTheOtherModeCannotShowTakesAReadableColorNearItsSeed() throws {
        let scheme = try Self.isolated { configuration in
            configuration.seeds.accent = .white
            configuration.policy.contrast[.accent] = Contrast(wcag21: 4.5)
            configuration.viewing[.light] = Self.conditions(white: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.0001)))
        }
        let target = scheme.light.viewing.correlates(of: .white)
        #expect(scheme.dark.viewing.color(.lightness(target.lightness), .chroma(0), .angle(target.hue)) == nil)
        #expect(scheme.dark[.accent].deltaE(to: .white) < 1e-6)
        #expect(grounds.filter { role in ratio(scheme.dark[.accent], on: scheme.dark[role], seenUnder: scheme.dark.viewing) < 4.5 } == [])
    }

    @Test func anAccentKeepsTheLightOfAWideGamut() throws {
        let red = PerceptualColor(gamut: .rec2020, linear: SIMD3(1, 0, 0))
        let scheme = try Self.isolated { configuration in (configuration.gamut, configuration.seeds.accent) = (.rec2020, red) }
        let drawn = scheme.light[.accent].linear(.sRGB)
        #expect(abs(drawn - SIMD3(1.66049, -0.12455, -0.01815)).max() < 1e-4)
    }

    @Test func aStatusTakesTheRoomBetweenTheColorsBeforeIt() throws {
        let scheme = try Self.isolated { configuration in
            (configuration.seeds.destructive, configuration.seeds.success, configuration.seeds.warning) = (.black, .white, .white)
            configuration.policy.contrast = Dictionary(uniqueKeysWithValues: statuses.prefix(3).map { role in (role, Contrast(wcag21: 4.5)) })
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
            sights.forEach { seen in seen.combinations(ofCount: 2).forEach { pair in #expect(pair[0].deltaE(to: pair[1]) >= 5 * PerceptualColor.jnd, "\(mode)") } }
        }
    }

    @Test(arguments: [([Contrast](), 64, 0, 0), ([.body], 0, 1, 3)]) func aCandidateLimitOnlyAffectsCategoricalColors(levels: [Contrast], limit: Int, sequential: Int, diverging: Int) throws {
        let scheme = try Self.isolated { configuration in
            configuration.policy.chartContrast = levels
            configuration.policy.chartCandidateLimit = limit
        }
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            #expect(appearance.chart.isEmpty)
            #expect(appearance.sequential.count == sequential)
            #expect(appearance.diverging.count == diverging)
            #expect(washes.filter { wash in appearance[wash].alpha != 0 } == [])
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
        try SolvedColorScheme.Mode.allCases.forEach { mode in
            let appearance = scheme[mode]
            expectNoDifference(Array(appearance.chart.keys), keys)
            expectNoDifference([appearance.sequential.count, appearance.diverging.count], [levels.count, 2 * levels.count + 1])
            let papers = grounds.map { role in appearance[role] }
            let values = papers.map { paper in luminance(paper, under: appearance.viewing) }
            let limiting = try #require(mode == .light ? values.min() : values.max())
            try keys.forEach { key in
                let ink = try #require(appearance.chart[key])
                let minimum = try #require(levels[key].wcag21)
                let expected = (limiting + 0.05) * (mode == .light ? 1 / minimum : minimum) - 0.05
                let measured = luminance(ink, under: appearance.viewing)
                #expect(abs(measured - expected) < 1e-5, "\(mode) key \(key)")
            }
            let continuous = appearance.sequential + appearance.diverging
            let unreadable = continuous.filter { ink in papers.contains { paper in ratio(ink, on: paper, seenUnder: appearance.viewing) < 7 - 1e-6 } }
            expectNoDifference(unreadable, [])
        }
    }

    // --- [VERIFICATION]

    @Test(arguments: SolvedColorScheme.Mode.allCases, Contrast.Preference.allCases) func monochromeRecoversFromMidGrayCanvases(moved: SolvedColorScheme.Mode, contrast: Contrast.Preference) throws {
        let (kept, light, dark): (SolvedColorScheme.Mode, Double, Double) = moved == .light ? (.dark, 0.62, 0.15) : (.light, 1, 0.38)
        let seeds = SolvedColorScheme.Seeds(light: color(light, 0.12, 210), dark: color(dark, 0.12, 30), accent: color(0.5, 0.22, 340))
        let scheme = try SolvedColorScheme(.init(seeds: seeds, variant: .monochrome, contrast: contrast), adjusting: [moved])
        expectNoDifference(unreadable(in: scheme), [])
        #expect(SolvedColorScheme.Role.allCases.filter { role in scheme[moved][role].oklch.chroma > 5e-3 } == [])
        expectNoDifference(scheme.configuration.seeds[canvas: kept], seeds[canvas: kept])
    }

    @Test(arguments: Contrast.Preference.allCases) func infeasibleCanvasesMoveTogetherAndKeepOtherSeeds(contrast: Contrast.Preference) throws {
        let seeds = SolvedColorScheme.Seeds(light: color(0.52), dark: color(0.49), accent: color(0.56, 0.1, 95))
        let configuration = SolvedColorScheme.Configuration(seeds: seeds, variant: .monochrome, contrast: contrast)
        try [Set<SolvedColorScheme.Mode>(), [.light]].forEach { allowed in
            let error = try #require(throws: ColorError.self) { try SolvedColorScheme(configuration, adjusting: allowed) }
            let rejected = Self.findings(in: error).compactMap { finding -> SolvedColorScheme.Mode? in
                switch (finding.target, finding.shortfall) {
                case (.role(.primary), .contrast(let layers, .wcag21, _, 7)) where layers == [.canvas]: finding.mode
                default: nil
                }
            }
            expectNoDifference(Set(rejected), Set(SolvedColorScheme.Mode.allCases).subtracting(allowed))
        }
        let solved = try SolvedColorScheme(configuration).configuration.seeds
        #expect(solved.light.luminance > seeds.light.luminance)
        #expect(solved.dark.luminance < seeds.dark.luminance)
        expectNoDifference(solved.accent, seeds.accent)
    }

    @Test func aDistanceShortByRoundingAloneStillCounts() {
        let minimum = 0.02 + 1e-9
        expectNoDifference([isDistinct(0.02, by: minimum), isDistinct(0.02, by: minimum.nextUp)], [true, false])
    }

    @Test(arguments: [(SolvedColorScheme.Variant.fidelity, 100, 6), (.monochrome, 100, 0), (.fidelity, 0, 0)] as [(SolvedColorScheme.Variant, Double, Int)])
    func statusColorsTooCloseAreNamedPairByPair(variant: SolvedColorScheme.Variant, separation: Double, pairs: Int) throws {
        let scheme = try Self.isolated { configuration in
            configuration.seeds = .init(light: .white, dark: .black, success: .white, warning: .white, destructive: .white, info: .white)
            configuration.variant = variant
            configuration.policy.contrast = Dictionary(uniqueKeysWithValues: statuses.map { role in (role, Contrast(wcag21: 1)) })
            configuration.policy.statusSeparation = separation
        }
        #expect(SolvedColorScheme.Mode.allCases.allSatisfy { mode in statuses.allSatisfy { role in scheme[mode][role].deltaE(to: .white) < 1e-6 } })
        let ordered: [(SolvedColorScheme.Role, SolvedColorScheme.Role)] = [
            (.success, .destructive), (.warning, .destructive), (.warning, .success), (.info, .destructive), (.info, .success), (.info, .warning)
        ]
        let expected = SolvedColorScheme.Mode.allCases.flatMap { mode in
            ordered.prefix(pairs).map { later, earlier in
                let distance = Self.leastDistance(scheme[mode][later], scheme[mode][earlier])
                return SolvedColorScheme.Finding(mode: mode, target: .role(later), shortfall: .distinction(from: earlier, measured: distance, minimum: 2))
            }
        }
        expectNoDifference(scheme.statusFindings, expected)
    }

    private static func findings(in error: ColorError) -> [SolvedColorScheme.Finding] {
        switch error {
        case .unverified(let findings): findings
        case .invalidHex: []
        }
    }

    @Test func aRatioNoInkReachesIsNamedOnEveryLayerOfBothModes() throws {
        let configuration = SolvedColorScheme.Configuration(policy: .init(contrast: [.primary: Contrast(wcag21: 22)]))
        let error = try #require(throws: ColorError.self) { try SolvedColorScheme(configuration, adjusting: []) }
        let findings = Self.findings(in: error)
        let expected = grounds.flatMap { ground in [[ground]] + washes.map { wash in [wash, ground] } }
        SolvedColorScheme.Mode.allCases.forEach { mode in
            let paths = findings.compactMap { finding -> [SolvedColorScheme.Role]? in
                switch (finding.mode, finding.target, finding.shortfall) {
                case (mode, .role(.primary), .contrast(let layers, .wcag21, _, 22)): layers
                default: nil
                }
            }
            #expect(paths.count == expected.count)
            expectNoDifference(Set(paths), Set(expected))
        }
    }

    @Test func refusedSchemesNameEveryShortfallWorstFirst() throws {
        let error = try #require(throws: ColorError.self) { try SolvedColorScheme(.init(distinction: 1)) }
        let findings = Self.findings(in: error)
        let shares = findings.map { finding in
            switch finding.shortfall {
            case .contrast(_, _, let measured, let minimum), .distinction(_, let measured, let minimum): measured / minimum
            case .gamut(_, let excess): 1 / (1 + excess)
            }
        }
        expectNoDifference(Set(findings.map(\.mode)), [.light, .dark])
        let targets = Set(findings.map(\.target))
        #expect(targets.contains(.role(.pressed)))
        #expect(targets.contains(.role(.selected)))
        #expect(shares.allSatisfy { share in share < 1 })
        #expect(shares.adjacentPairs().allSatisfy { worse, better in worse <= better })
    }
}
