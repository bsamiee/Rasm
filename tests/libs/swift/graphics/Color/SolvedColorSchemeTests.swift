internal import Color
internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func color(_ lightness: Double, _ chroma: Double = 0, _ hue: Double? = nil) -> PerceptualColor { PerceptualColor(oklch: .init(lightness: lightness, chroma: chroma, hue: hue)) }

private func ratio(_ ink: PerceptualColor, on paper: PerceptualColor, seenUnder viewing: ViewingConditions) -> Double {
    let luminances = [ink.composited(over: paper), paper].map { layer in
        let linear = viewing.corresponding(layer).linear(.sRGB).clamped(lowerBound: .zero, upperBound: .one)
        return 0.2126 * linear.x + 0.7152 * linear.y + 0.0722 * linear.z + 0.05
    }
    return max(luminances[0], luminances[1]) / min(luminances[0], luminances[1])
}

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

private func turn(from seed: PerceptualColor, to color: PerceptualColor) -> Double { ((color.oklch.hue ?? .nan) - (seed.oklch.hue ?? .nan)).remainder(dividingBy: 360) }

// --- [TESTS] ---------------------------------------------------------------------------

struct SolvedColorSchemeTests {
    private static let greenHover: SolvedColorScheme.Configuration = {
        var configuration = SolvedColorScheme.Configuration()
        configuration.policy.inks[.hover] = .success
        return configuration
    }()

    @Test(arguments: SolvedColorScheme.Variant.allCases, Contrast.Preference.allCases) func everyInkReadsOnEverySurface(variant: SolvedColorScheme.Variant, contrast: Contrast.Preference) throws {
        let scheme = try SolvedColorScheme(.init(variant: variant, contrast: contrast))
        expectNoDifference(unreadable(in: scheme), [])
        expectNoDifference(scheme.light.chart.keys, scheme.dark.chart.keys)
    }

    @Test(
        arguments: [(moved: SolvedColorScheme.Mode.light, kept: SolvedColorScheme.Mode.dark, light: 0.62, dark: 0.15), (moved: .dark, kept: .light, light: 1, dark: 0.38)], Contrast.Preference.allCases
    ) func monochromeRecoversFromMidGrayCanvases(canvas: (moved: SolvedColorScheme.Mode, kept: SolvedColorScheme.Mode, light: Double, dark: Double), contrast: Contrast.Preference) throws {
        let seeds = SolvedColorScheme.Seeds(light: color(canvas.light, 0.12, 210), dark: color(canvas.dark, 0.12, 30), accent: color(0.5, 0.22, 340))
        let scheme = try SolvedColorScheme(.init(seeds: seeds, variant: .monochrome, contrast: contrast), adjusting: [canvas.moved])
        expectNoDifference(unreadable(in: scheme), [])
        #expect(SolvedColorScheme.Role.allCases.allSatisfy { role in scheme[canvas.moved][role].oklch.chroma <= 5e-3 })
        expectNoDifference(scheme.configuration.seeds[canvas: canvas.kept], seeds[canvas: canvas.kept])
    }

    @Test(arguments: [SolvedColorScheme.Seeds(), .colorBlindSafe], Contrast.Preference.allCases) func statusColorsStayApartForEveryDichromacy(
        seeds: SolvedColorScheme.Seeds, contrast: Contrast.Preference
    ) throws {
        let scheme = try SolvedColorScheme(.init(seeds: seeds, contrast: contrast))
        let roles: [SolvedColorScheme.Role] = [.success, .warning, .destructive, .info]
        let confused = [scheme.light, scheme.dark].flatMap { appearance in
            roles.indices.flatMap { index in
                roles[(index + 1)...].filter { other in appearance[roles[index]].isConfusable(with: appearance[other], minimumDistance: 0.0399) }.map { other in "\(roles[index]) \(other)" }
            }
        }
        expectNoDifference(confused, [])
    }

    @Test(arguments: [Gamut.displayP3, .rec2020]) func seedsOnTheGamutBoundaryStayInsideAndReadable(gamut: Gamut) throws {
        let (red, green) = (PerceptualColor(oklch: gamut.cusp(hue: 29.2)), PerceptualColor(oklch: gamut.cusp(hue: 142.5)))
        let scheme = try SolvedColorScheme(.init(seeds: .init(accent: red, success: green, destructive: red), variant: .vibrant, gamut: gamut), adjusting: [.dark])
        expectNoDifference(unreadable(in: scheme), [])
        #expect(SolvedColorScheme.Role.allCases.allSatisfy { role in scheme.light[role].inGamut(gamut) && scheme.dark[role].inGamut(gamut) })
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

    @Test func aWashTakesTheHueOfTheInkItsPolicyNames() throws {
        let scheme = try SolvedColorScheme(Self.greenHover)
        #expect(turn(from: scheme.configuration.seeds.success, to: scheme.light[.hover]).magnitude < 1)
    }

    @Test func textReadsOnAWashOfAnotherInk() throws { expectNoDifference(unreadable(in: try SolvedColorScheme(Self.greenHover)), []) }

    @Test func eachChartColorTurnsTheHueOfTheAccentAsFarAsThePolicyStates() throws {
        let scheme = try SolvedColorScheme(.init(policy: .init(chartHueTurn: 100)))
        let turns = scheme.light.chart.map { index, color in (turn(from: scheme.configuration.seeds.accent, to: color) - 100 * Double(index)).remainder(dividingBy: 360) }
        try #require(turns.count > 1)
        #expect(turns.filter { excess in !(excess.magnitude < 1) } == [])
    }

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

    @Test func statedViewingConditionsHoldForTheirModeAlone() throws {
        let night = ViewingConditions(luminance: 20, ambient: 0, background: PerceptualColor(gamut: .sRGB, linear: SIMD3(repeating: 0.05)))
        let (plain, dimmed) = try (SolvedColorScheme(), SolvedColorScheme(.init(viewing: [.dark: night])))
        expectNoDifference(dimmed.dark.viewing, night)
        expectNoDifference(dimmed.light.viewing, plain.light.viewing)
    }

    @Test(arguments: [("#000", SolvedColorScheme.Mode.dark), ("#fff", .light), ("#00f", .dark), ("#ff0", .light)]) func canvasesWhiteTextReadsOnAreDark(
        canvas: String, mode: SolvedColorScheme.Mode
    ) throws { expectNoDifference(SolvedColorScheme.Mode(canvas: try #require(PerceptualColor(hex: canvas))), mode) }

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
        #expect(Set(findings.map(\.target)).count > 1)
        #expect(shares.allSatisfy { share in share < 1 })
        #expect(zip(shares, shares.dropFirst()).allSatisfy { worse, better in worse <= better })
    }
}
