internal import Algorithms
internal import Encoding
internal import MemberwiseInit
public import OrderedCollections
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let planes: [SolvedColorScheme.Role] = [.canvas, .surface, .panel]
private let raised: [SolvedColorScheme.Role] = [.overlay, .raisedSurface]

// --- [TYPES] ---------------------------------------------------------------------------

public struct SolvedColorScheme: Hashable, Sendable {
    public enum Variant: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case fidelity
        case tonal
        case vibrant
        case monochrome
    }

    public enum Mode: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case light
        case dark

        public init(canvas: PerceptualColor) {
            let evaluation = Contrast.Evaluation(backdrops: [canvas])
            self = evaluation.margin(of: .white, .text) > evaluation.margin(of: .black, .text) ? .dark : .light
        }
    }

    public enum Role: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case canvas
        case surface
        case panel
        case overlay
        case raisedSurface
        case disabledSurface
        case hover
        case pressed
        case highlight
        case selected
        case destructiveSurface
        case primary
        case secondary
        case muted
        case accent
        case success
        case warning
        case destructive
        case info
        case disabled
        case controlBorder
        case borderFocused
        case borderAccent
        case borderDestructive
        case primaryForeground
        case primaryHover
        case primaryPressed
        case accentForeground
        case accentHover
        case accentPressed
        case destructiveForeground
        case destructiveHover
        case destructivePressed
        case borderSubtle
        case border
        case scrim
        case shadow

        package static let surfaces = planes + raised
        package static let overlays: [Self] = [.hover, .pressed, .highlight, .selected, .destructiveSurface, .disabledSurface]

        package static let fills: [(label: Self, rest: Self, hover: Self, pressed: Self)] = [
            (.primaryForeground, .primary, .primaryHover, .primaryPressed), (.accentForeground, .accent, .accentHover, .accentPressed),
            (.destructiveForeground, .destructive, .destructiveHover, .destructivePressed)
        ]

        fileprivate static let statuses: [Self] = [.destructive, .success, .warning, .info]
    }

    @MemberwiseInit(.public) public struct Seeds: Codable, Hashable, Sendable {
        public static let colorBlindSafe = Self(
            accent: .init(encodedBytes: SIMD3(0, 114, 178)), success: .init(encodedBytes: SIMD3(0, 158, 115)), warning: .init(encodedBytes: SIMD3(230, 159, 0)),
            destructive: .init(encodedBytes: SIMD3(213, 94, 0)), info: .init(encodedBytes: SIMD3(86, 180, 233)))

        public var light: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.96, chroma: 0.008, hue: 260))
        public var dark: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.15, chroma: 0.008, hue: 260))
        public var accent: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.18, hue: 32))
        public var success: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.16, hue: 148))
        public var warning: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.70, chroma: 0.16, hue: 80))
        public var destructive: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.58, chroma: 0.20, hue: 25))
        public var info: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.16, hue: 245))

        public subscript(canvas mode: Mode) -> PerceptualColor {
            get { mode == .light ? light : dark }
            set {
                switch mode {
                case .light: light = newValue
                case .dark: dark = newValue
                }
            }
        }

        fileprivate func color(of role: Role) -> PerceptualColor? {
            switch role {
            case .accent: accent
            case .success: success
            case .warning: warning
            case .destructive: destructive
            case .info: info
            default: nil
            }
        }

        fileprivate func tuned(for variant: Variant, in gamut: Gamut) -> Self {
            func fit(_ seed: PerceptualColor) -> PerceptualColor { seed.gamutMapped(to: gamut) }
            func neutral(_ seed: PerceptualColor) -> PerceptualColor { seed.adjusted(in: gamut) { $0.chroma = 0 } }
            let (canvas, ink): ((PerceptualColor) -> PerceptualColor, (PerceptualColor) -> PerceptualColor) =
                switch variant {
                case .fidelity: (fit, fit)
                case .tonal: ({ seed in seed.adjusted(in: gamut) { $0.hue = accent.oklch.hue ?? $0.hue } }, fit)
                case .vibrant: (fit, { seed in seed.adjusted(in: gamut) { $0.chroma = .greatestFiniteMagnitude } })
                case .monochrome: (neutral, neutral)
                }
            return Self(
                light: canvas(light).withAlpha(1), dark: canvas(dark).withAlpha(1), accent: ink(accent), success: ink(success), warning: ink(warning), destructive: ink(destructive), info: ink(info))
        }
    }

    @MemberwiseInit(.public) public struct Policy: Codable, Hashable, Sendable {
        public var contrast: [Role: Contrast] = [
            .primary: .body, .secondary: .text, .muted: .text, .accent: .text, .success: .text, .warning: .text, .destructive: .text, .info: .text, .disabled: .ui, .controlBorder: .ui,
            .borderFocused: .ui, .borderAccent: .ui, .borderDestructive: .ui, .primaryForeground: .text, .accentForeground: .text, .destructiveForeground: .text
        ]

        public var separation: [Role: Double] = [.hover: 2, .pressed: 4, .highlight: 2, .selected: 4, .destructiveSurface: 4, .disabledSurface: 1, .shadow: 4]
        public var borderStrength: [Role: Double] = [.borderSubtle: 1.0 / 3, .border: 2.0 / 3]
        public var promotion: [Contrast] = [.large, .text, .body]
        public var inks: [Role: Role] = [.highlight: .accent, .selected: .accent, .destructiveSurface: .destructive]
        public var chartContrast: [Contrast] = [.ui, .large, .text, .body]

        public var statusSeparation: Double = 2
        public var chartSeparation: Double = 2
        public var chartCandidateLimit: Int = 64
        public var chartHueTurn: Double = 180 * (3 - 5.0.squareRoot())
        public var divergingHueTurn: Double = 180
    }

    @MemberwiseInit(.public) public struct Configuration: Codable, Hashable, Sendable {
        public var seeds: Seeds = Seeds()
        public var variant: Variant = .fidelity
        public var contrast: Contrast.Preference = .standard
        public var distinction: Double = PerceptualColor.jnd
        public var gamut: Gamut = .sRGB
        public var viewing: [Mode: ViewingConditions] = [:]
        public var policy: Policy = Policy()

        fileprivate var chartContrast: [Contrast] { Array(policy.chartContrast.lazy.map { minimum in minimum.promoted(for: contrast, through: policy.promotion) }.uniqued()) }

        public func contrast(of role: Role) -> Contrast? { policy.contrast[role]?.promoted(for: contrast, through: policy.promotion) }

        public func separation(of role: Role, from ground: Role = .canvas) -> Double? { role == ground ? nil : separation(for: role) }

        fileprivate func separation(for role: Role) -> Double? { policy.separation[role].map { steps in max(0, steps) * distinction } ?? (Role.surfaces.contains(role) ? distinction : nil) }

        fileprivate func replacing(_ canvas: PerceptualColor, for mode: Mode) -> Self {
            var next = self
            next.seeds[canvas: mode] = canvas
            return next
        }
    }

    public struct Appearance: Codable, Hashable, Sendable {
        public let viewing: ViewingConditions
        public let colors: [Role: PerceptualColor]
        public let chart: OrderedDictionary<Int, PerceptualColor>
        public let sequential: [PerceptualColor]
        public let diverging: [PerceptualColor]

        public subscript(role: Role) -> PerceptualColor { colors[role] ?? .clear }

        fileprivate func series(at levels: [Contrast]) -> [(target: Finding.Target, color: PerceptualColor, minimum: Contrast)] {
            let floor = levels.first ?? Contrast()
            let categorical = chart.map { key, color in (target: Finding.Target.categorical(key), color: color, minimum: levels[key % levels.count]) }
            let ramp = sequential.enumerated().map { index, color in (target: Finding.Target.sequential(index), color: color, minimum: floor) }
            return categorical + ramp + diverging.enumerated().map { index, color in (target: Finding.Target.diverging(index), color: color, minimum: floor) }
        }
    }

    @MemberwiseInit(.public) public struct Finding: Equatable, Hashable, Sendable {
        public enum Target: Hashable, Sendable {
            case role(Role)
            case categorical(Int)
            case sequential(Int)
            case diverging(Int)
        }

        public enum Shortfall: Hashable, Sendable {
            case contrast(on: [Role], Contrast.Algorithm, measured: Double, minimum: Double)
            case distinction(from: Role, measured: Double, minimum: Double)
            case gamut(Gamut, excess: Double)
        }

        public let mode: Mode
        public let target: Target
        public let shortfall: Shortfall

        fileprivate var severity: Double {
            switch shortfall {
            case .contrast(_, _, let measured, let minimum), .distinction(_, let measured, let minimum): minimum.isFinite ? 1 - measured / minimum : 1
            case .gamut(_, let excess): excess / (1 + excess)
            }
        }
    }

    public static let `default`: Self = { do throws(ColorError) { return try Self() } catch { preconditionFailure("Default color scheme failed verification: \(error)") } }()

    public let configuration: Configuration
    public let light: Appearance
    public let dark: Appearance

    public init(_ configuration: Configuration = Configuration(), adjusting modes: Set<Mode> = Set(Mode.allCases)) throws(ColorError) {
        var bounded = configuration
        bounded.distinction = max(PerceptualColor.jnd, configuration.distinction)
        do throws(ColorError) { self = try Self(deriving: bounded) } catch .unverified(let findings) where !modes.isEmpty {
            let failed = Set(findings.map(\.mode))
            let order = Mode.allCases.filter(modes.contains).sorted { lhs, rhs in !failed.contains(lhs) && failed.contains(rhs) }
            self = try Self.corrected(bounded, adjusting: order)
        }
    }

    private init(deriving configuration: Configuration) throws(ColorError) {
        let derivations = Derivation.modes(of: configuration)
        let (light, dark) = (derivations.light.solved(), derivations.dark.solved())
        self.init(configuration, light: light, dark: dark)
        let failures = chain(light.shortfalls(in: .light, including: self.light), dark.shortfalls(in: .dark, including: self.dark))
        let findings = failures.sorted { lhs, rhs in lhs.severity > rhs.severity }
        try ColorError.require(findings.isEmpty, .unverified(findings))
    }

    private init(_ configuration: Configuration, light: Palette, dark: Palette) {
        let levels = light.derivation.levels
        let gap = configuration.policy.chartSeparation * configuration.distinction
        let keys = 0..<max(0, configuration.policy.chartCandidateLimit)
        let start = (keys: keys, accepted: [(light: Sight, dark: Sight)]())
        let pairs = sequence(state: start) { state -> (Int, (light: PerceptualColor, dark: PerceptualColor))? in
            state.keys.prefix(levels.count).firstNonNil { key in
                let seed = light.turned(Double(key) * configuration.policy.chartHueTurn)
                let minimum = levels[key % levels.count]
                func admitted(_ palette: Palette, apartFrom others: some Sequence<Sight>) -> (color: PerceptualColor, sight: Sight?)? {
                    let tone = palette.backdrops.evaluation.tones([minimum], from: seed, in: configuration.gamut)[0]
                    let sight = tone.isMet && gap > 0 ? Sight(tone.color) : nil
                    let distinct = sight.map { sight in others.allSatisfy { other in sight.distance(to: other) >= gap } } ?? true
                    return tone.isMet && distinct ? (tone.color, sight) : nil
                }
                return admitted(light, apartFrom: state.accepted.lazy.map(\.light)).flatMap { bright in
                    admitted(dark, apartFrom: state.accepted.lazy.map(\.dark)).map { dim in
                        switch (bright.sight, dim.sight) {
                        case (let light?, let dark?): state.accepted.append((light, dark))
                        default: break
                        }
                        state.keys = (key + 1)..<keys.upperBound
                        return (key, (bright.color, dim.color))
                    }
                }
            }
        }
        let chart = OrderedDictionary(uniqueKeysWithValues: pairs)
        self.configuration = configuration
        self.light = light.appearance(chart.mapValues(\.light))
        self.dark = dark.appearance(chart.mapValues(\.dark))
    }

    public subscript(mode: Mode) -> Appearance {
        switch mode {
        case .light: light
        case .dark: dark
        }
    }

    // --- [CORRECTION] ------------------------------------------------------------------

    private static func corrected(_ configuration: Configuration, adjusting modes: [Mode]) throws(ColorError) -> Self {
        let seeds = configuration.seeds
        let extreme = modes.reduce(configuration) { held, mode in held.replacing(seeds[canvas: mode].adjusted(in: configuration.gamut) { color in color.lightness = mode == .light ? 1 : 0 }, for: mode)
        }
        return try modes.reduce(Self(deriving: extreme)) { held, mode in held.restored(mode, to: seeds[canvas: mode]) }
    }

    private func restored(_ mode: Mode, to original: PerceptualColor) -> Self {
        let (first, last) = (original.oklab.x, configuration.seeds[canvas: mode].oklab.x)
        func moved(_ lightness: Double) -> Configuration {
            configuration.replacing(lightness == first ? original : original.adjusted(in: configuration.gamut) { color in color.lightness = lightness }, for: mode)
        }
        func trial(_ lightness: Double) -> Self? {
            func fits(_ palette: Palette, in mode: Mode, series: Appearance? = nil) -> Bool {
                var failures = palette.shortfalls(in: mode, roles: series == nil ? Role.allCases : [], including: series).makeIterator()
                return failures.next() == nil
            }
            let configuration = moved(lightness)
            let derivations = Derivation.modes(of: configuration)
            let light = derivations.light.solved()
            lazy var dark = derivations.dark.solved()
            lazy var pair = Self(configuration, light: light, dark: dark)
            let rolesFit = fits(light, in: .light) && fits(dark, in: .dark)
            return rolesFit && fits(light, in: .light, series: pair.light) && fits(dark, in: .dark, series: pair.dark) ? pair : nil
        }
        func hosted() -> Self {
            let start =
                firstAccepted(from: first, to: last) { lightness in
                    lightness
                } where: { lightness in
                    Derivation.areFeasible(in: moved(lightness))
                } ?? first
            let nearest = start == first ? nil : trial(start)
            return nearest ?? refined(from: start, to: (last, Optional(self)), along: trial) { $0 != nil } ?? self
        }
        return trial(first) ?? hosted()
    }

    // --- [VERIFICATION] ----------------------------------------------------------------

    public var statusFindings: [Finding] {
        let gap = configuration.policy.statusSeparation * configuration.distinction
        let modes = configuration.variant != .monochrome && gap > 0 ? Mode.allCases : []
        return modes.flatMap { mode in
            let seen = Role.statuses.map { role in (role: role, sight: Sight(self[mode][role])) }
            return seen.indices.flatMap { later in
                seen[..<later].compactMap { earlier -> Finding? in
                    let distance: Double = seen[later].sight.distance(to: earlier.sight)
                    return distance < gap ? Finding(mode: mode, target: .role(seen[later].role), shortfall: .distinction(from: earlier.role, measured: distance, minimum: gap)) : nil
                }
            }
        }
    }
}

extension SolvedColorScheme.Finding.Target: CustomStringConvertible {
    public var description: String {
        switch self {
        case .role(let role): role.rawValue
        case .categorical(let index): "categorical \(index)"
        case .sequential(let index): "sequential \(index)"
        case .diverging(let index): "diverging \(index)"
        }
    }
}

extension SolvedColorScheme.Finding: CustomStringConvertible {
    public var description: String {
        switch shortfall {
        case .contrast(let layers, let algorithm, let measured, let minimum): "\(mode) \(target) on \(layers.map(\.rawValue).joined(separator: " ")) \(algorithm) \(measured) below \(minimum)"
        case .distinction(let ground, let measured, let minimum): "\(mode) \(target) from \(ground) \(measured) below \(minimum)"
        case .gamut(let gamut, let excess): "\(mode) \(target) outside \(gamut) by \(excess)"
        }
    }
}

private struct Sight {
    private let coordinates: [4 of SIMD3<Double>]

    init(_ color: PerceptualColor) { coordinates = InlineArray { index in index == 0 ? color.oklab : ColorDeficiency.dichromacies[index - 1].simulate(color).oklab } }

    func distance(to other: Self) -> Double { coordinates.indices.reduce(Double.infinity) { nearest, index in min(nearest, simd_distance(coordinates[index], other.coordinates[index])) } }
}

private struct Backdrops {
    let roles: [[SolvedColorScheme.Role]]
    let evaluation: Contrast.Evaluation

    private static let paths = SolvedColorScheme.Role.surfaces.flatMap { ground in [[ground]] + SolvedColorScheme.Role.overlays.map { overlay in [overlay, ground] } }

    init(_ colors: [SolvedColorScheme.Role: PerceptualColor], over states: [SolvedColorScheme.Role]? = nil, viewing: ViewingConditions) {
        let complete = SolvedColorScheme.Role.surfaces.allSatisfy { colors[$0] != nil }
        roles = states.map { states in states.map { [$0] } } ?? (complete ? Self.paths : Self.paths.filter { path in path.last.flatMap { colors[$0] } != nil })
        let layers = roles.map { path in
            let front = colors[path[0]] ?? .clear
            return path.count == 1 ? front : front.composited(over: colors[path[1]] ?? .clear)
        }
        evaluation = Contrast.Evaluation(backdrops: layers, view: viewing.corresponding)
    }
}

extension SolvedColorScheme {
    fileprivate struct Palette {
        let derivation: Derivation
        let colors: [Role: PerceptualColor]
        let backdrops: Backdrops
        let threshold: PerceptualColor

        func turned(_ degrees: Double) -> PerceptualColor { derivation.seeds.accent.adjusted(in: derivation.configuration.gamut) { color in color.hue = color.hue.map { hue in hue + degrees } } }

        func appearance(_ chart: OrderedDictionary<Int, PerceptualColor>) -> Appearance {
            let evaluation = backdrops.evaluation
            let (viewing, canvas, levels) = (derivation.viewing, derivation.canvas, derivation.levels)
            let (policy, gamut) = (derivation.configuration.policy, derivation.configuration.gamut)
            func ramps(_ floor: Contrast) -> (sequential: [PerceptualColor], diverging: [PerceptualColor]) {
                let extremes = levels.count > 1 ? [floor, levels[levels.count - 1]] : [floor]
                let count = policy.chartContrast.count
                func readable(_ color: PerceptualColor) -> PerceptualColor { evaluation.solve(floor, from: color, in: gamut, toward: derivation.direction).color }
                func arm(_ seed: PerceptualColor) -> [PerceptualColor] {
                    let ends = evaluation.tones(extremes, from: seed, in: gamut).map(\.color).sorted { lhs, rhs in viewing.distance(from: canvas, to: lhs) < viewing.distance(from: canvas, to: rhs) }
                    return switch ends.count {
                    case 1: Array(repeating: readable(ends[0]), count: count)
                    case _ where ends.allSatisfy({ $0.alpha == 1 }): (0..<count).map { index in readable(ends[0].mixed(with: ends[1], ratio: Double(index) / Double(count - 1))) }
                    default: ColorGradient(colors: ends, interpolation: .oklab).evenlySpaced(count).map(readable)
                    }
                }
                let sequential = arm(derivation.seeds.accent)
                return (sequential, arm(turned(policy.divergingHueTurn)).reversed() + [readable(threshold)] + sequential)
            }
            let colorsByLevel = levels.first.map(ramps)
            return Appearance(viewing: viewing, colors: colors, chart: chart, sequential: colorsByLevel?.sequential ?? [], diverging: colorsByLevel?.diverging ?? [])
        }

        func shortfalls(in mode: Mode, roles: [Role] = Role.allCases, including appearance: Appearance? = nil) -> some Sequence<Finding> {
            let (configuration, viewing) = (derivation.configuration, derivation.viewing)
            let gamut = configuration.gamut
            func paint(_ role: Role) -> PerceptualColor { colors[role] ?? .clear }
            let targets = chain(
                roles.lazy.map { role in (target: Finding.Target.role(role), color: paint(role), minimum: configuration.contrast(of: role) ?? Contrast()) },
                appearance?.series(at: derivation.levels) ?? [])
            let readable = targets.lazy.flatMap { target, color, minimum in
                let behind = Role.fills.first { fill in target == .role(fill.label) }.map { fill in Backdrops(colors, over: [fill.rest, fill.hover, fill.pressed], viewing: viewing) } ?? backdrops
                return behind.evaluation.measurements(of: color, minimum.checks).lazy.filter { reading in !(reading.margin >= 1) }.map { reading in
                    Finding(mode: mode, target: target, shortfall: .contrast(on: behind.roles[reading.backdrop], reading.algorithm, measured: abs(reading.measured), minimum: reading.minimum))
                }
            }
            let contained = targets.lazy.compactMap { target, color, _ -> Finding? in
                let channels = color.linear(gamut)
                let excess = max(0, -channels.min(), channels.max() - 1)
                return excess > 1e-6 ? Finding(mode: mode, target: target, shortfall: .gamut(gamut, excess: excess)) : nil
            }
            let distinct = product(roles.isEmpty ? [] : Role.surfaces + Role.overlays, Role.surfaces).lazy.compactMap { role, ground -> Finding? in
                configuration.separation(of: role, from: ground).flatMap { minimum in
                    let distance = viewing.distance(from: paint(ground), to: paint(role).composited(over: paint(ground)))
                    return isDistinct(distance, by: minimum) ? nil : Finding(mode: mode, target: .role(role), shortfall: .distinction(from: ground, measured: distance, minimum: minimum))
                }
            }
            return chain(chain(readable, contained), distinct)
        }
    }
}

private struct Derivation {
    private struct UnreachableAppearance: Error {}

    private struct Placement {
        let colors: [SolvedColorScheme.Role: PerceptualColor]
        let backdrops: Backdrops
        let isReadable: Bool
    }

    let configuration: SolvedColorScheme.Configuration
    let levels: [Contrast]
    let seeds: SolvedColorScheme.Seeds
    let canvas: PerceptualColor
    let contrasting: PerceptualColor
    let viewing: ViewingConditions
    let reference: ViewingConditions

    private var gamut: Gamut { configuration.gamut }
    private var isLight: Bool { canvas.luminance > contrasting.luminance }
    var direction: Contrast.Direction { isLight ? .darker : .lighter }
    private var black: PerceptualColor { PerceptualColor(gamut: gamut, linear: .zero) }
    private var white: PerceptualColor { PerceptualColor(gamut: gamut, linear: .one) }

    static func modes(of configuration: SolvedColorScheme.Configuration) -> (light: Self, dark: Self) {
        let seeds = configuration.seeds.tuned(for: configuration.variant, in: configuration.gamut)
        let levels = configuration.chartContrast
        let light = configuration.viewing[.light] ?? ViewingConditions.sRGB.surrounded(by: seeds.light)
        let dark = configuration.viewing[.dark] ?? ViewingConditions.sRGB.surrounded(by: seeds.dark)
        return (
            Self(configuration: configuration, levels: levels, seeds: seeds, canvas: seeds.light, contrasting: seeds.dark, viewing: light, reference: light),
            Self(configuration: configuration, levels: levels, seeds: seeds, canvas: seeds.dark, contrasting: seeds.light, viewing: dark, reference: light)
        )
    }

    static func areFeasible(in configuration: SolvedColorScheme.Configuration) -> Bool {
        let derivations = modes(of: configuration)
        return derivations.light.arranged().isFeasible && derivations.dark.arranged().isFeasible
    }

    private func minimum(_ role: SolvedColorScheme.Role) -> Contrast { configuration.contrast(of: role) ?? Contrast() }

    private func overlay(_ role: SolvedColorScheme.Role, over surfaces: [PerceptualColor]) -> PerceptualColor {
        let distance = configuration.separation(of: role) ?? 0
        let ink = configuration.policy.inks[role].flatMap { source in
            seeds.color(of: source).map { seed in
                surfaces.allSatisfy { ground in isDistinct(viewing.distance(from: ground, to: seed), by: distance) }
                    ? seed : seed.withContrast(minimum(source), against: surfaces, in: gamut, toward: direction, view: viewing.corresponding).color
            }
        }
        return viewing.overlay(ink ?? (role == .shadow ? black : contrasting), over: surfaces, minimumDistance: distance)
    }

    private func step(from source: PerceptualColor, toward target: PerceptualColor, by step: Double) -> PerceptualColor {
        let isTinted = configuration.variant == .monochrome && viewing.glare > 0 && viewing.white.oklch.hue != nil
        let stepped =
            isTinted
            ? firstAccepted(from: 0, to: 1, steps: Double.significandBitCount) { ratio in
                source.mixed(with: target, ratio: ratio, in: .linear)
            } where: { color in
                viewing.distance(from: source, to: color) >= step
            } ?? target : viewing.step(from: source, toward: target, by: step)
        return stepped.gamutMapped(to: gamut)
    }

    // --- [SURFACES] --------------------------------------------------------------------

    private func arranged() -> (colors: [SolvedColorScheme.Role: PerceptualColor], backdrops: Backdrops, isFeasible: Bool) {
        let (extreme, opposite) = isLight ? (black, white) : (white, black)
        let surfaces = SolvedColorScheme.Role.surfaces
        let minimums = configuration.policy.contrast.keys.filter { role in !SolvedColorScheme.Role.fills.contains { fill in role == fill.label } }.map(minimum) + levels
        let strictest = Contrast.strictest(minimums)
        let origin = (role: SolvedColorScheme.Role.canvas, color: canvas)
        func spacing(_ role: SolvedColorScheme.Role) -> Double { configuration.separation(for: role) ?? configuration.distinction }
        func gap(_ first: SolvedColorScheme.Role, _ second: SolvedColorScheme.Role) -> Double { max(spacing(first), spacing(second)) }
        func fits(_ role: SolvedColorScheme.Role, _ color: PerceptualColor, among others: ArraySlice<(role: SolvedColorScheme.Role, color: PerceptualColor)>) -> Bool {
            others.allSatisfy { other in isDistinct(viewing.distance(from: other.color, to: color), by: gap(role, other.role)) }
        }
        func separated(_ grounds: [(role: SolvedColorScheme.Role, color: PerceptualColor)]) -> Bool {
            grounds.indexed().allSatisfy { index, ground in fits(ground.role, ground.color, among: grounds[..<index]) }
        }
        func painted(_ placed: [(role: SolvedColorScheme.Role, color: PerceptualColor)], adding next: (role: SolvedColorScheme.Role, color: PerceptualColor)? = nil) -> Placement {
            let grounds = chain(placed, CollectionOfOne(next).compacted())
            let colors = grounds.map(\.color)
            let overlays = SolvedColorScheme.Role.overlays.map { role in (role, overlay(role, over: colors)) }
            let paints = Dictionary(uniqueKeysWithValues: chain(grounds.lazy.map { ($0.role, $0.color) }, overlays))
            let backdrops = Backdrops(paints, viewing: viewing)
            return Placement(colors: paints, backdrops: backdrops, isReadable: backdrops.evaluation.margin(of: extreme, strictest) >= 1)
        }
        func line(
            _ roles: ArraySlice<SolvedColorScheme.Role>, from start: (role: SolvedColorScheme.Role, color: PerceptualColor), toward end: PerceptualColor
        ) -> ArraySlice<(role: SolvedColorScheme.Role, color: PerceptualColor)> {
            roles.reductions(start) { previous, role in (role: role, color: step(from: previous.color, toward: end, by: gap(previous.role, role))) }.dropFirst()
        }

        let layouts = planes.indices.reversed().lazy.map { turning -> [(role: SolvedColorScheme.Role, color: PerceptualColor)] in
            let flat: [(role: SolvedColorScheme.Role, color: PerceptualColor)] =
                [origin] + line(planes[...turning].dropFirst(), from: origin, toward: contrasting) + line(planes.dropFirst(turning + 1), from: origin, toward: opposite)
            let lightest = flat.max { lhs, rhs in lhs.color.luminance < rhs.color.luminance } ?? origin
            return flat + line(raised[...], from: lightest, toward: white)
        }
        let preferred = layouts.filter(separated).map { grounds in painted(grounds) }.first(where: \.isReadable)
        return preferred.map { result in (result.colors, result.backdrops, true) }
            ?? {
                let ends = [contrasting, opposite] + [contrasting, opposite].flatMap(apexes)
                let tints = [seeds.accent] + SolvedColorScheme.Role.statuses.compactMap(seeds.color(of:))
                let order = [origin.role] + surfaces.dropFirst().sorted { lhs, rhs in spacing(lhs) < spacing(rhs) }
                func grounds(_ colors: [SolvedColorScheme.Role: PerceptualColor]) -> [(role: SolvedColorScheme.Role, color: PerceptualColor)] {
                    order.compactMap { role in colors[role].map { (role, $0) } }
                }
                let result =
                    order.dropFirst().reduce(Optional<Placement>.none) { prior, role in
                        let placed = prior.map { grounds($0.colors) } ?? [origin]
                        func candidate(_ start: (role: SolvedColorScheme.Role, color: PerceptualColor), toward end: PerceptualColor) -> Placement? {
                            let color = step(from: start.color, toward: end, by: gap(start.role, role))
                            let choice = fits(role, color, among: placed[...]) ? painted(placed, adding: (role, color)) : nil
                            return choice.flatMap { result in result.isReadable ? result : nil }
                        }
                        let previous = placed.last ?? origin
                        let next =
                            ends.firstNonNil { end in placed.reversed().firstNonNil { start in candidate(start, toward: end) } }
                            ?? tints.firstNonNil { tint in candidate(previous, toward: tint.adjusted(in: gamut) { color in color.lightness = previous.color.oklab.x }.withAlpha(1)) }
                        return next ?? painted(placed, adding: (role, step(from: previous.color, toward: contrasting, by: gap(previous.role, role))))
                    } ?? painted([origin])
                return (result.colors, result.backdrops, result.isReadable && separated(grounds(result.colors)))
            }()
    }

    private func apexes(toward end: PerceptualColor) -> [PerceptualColor] {
        let glared = viewing.withGlare(canvas)
        let origin = glared.oklab
        let tint = viewing.withGlare(contrasting).oklab - origin
        let span = viewing.withGlare(end).oklab - origin
        let direction = SIMD3(0, tint.y, tint.z)
        let across = direction - span * (simd_dot(direction, span) / simd_length_squared(span))
        let height = across * sqrt(0.75 * simd_length_squared(span) / simd_length_squared(across))
        return configuration.variant != .monochrome && hypot(tint.y, tint.z) > 1e-5 && all(abs(height) .<= .greatestFiniteMagnitude)
            ? [height, -height].map { height in viewing.withoutGlare(PerceptualColor(oklab: origin + span / 2 + height, alpha: glared.alpha)) } : []
    }

    // --- [INKS] ------------------------------------------------------------------------

    func solved() -> SolvedColorScheme.Palette {
        let extreme = isLight ? black : white
        let (painted, backdrops, _) = arranged()
        let surfaces = SolvedColorScheme.Role.surfaces.compactMap { role in painted[role] }
        let evaluation = backdrops.evaluation
        let limit = viewing.project(extreme).lightness

        func readable(_ color: PerceptualColor, _ minimum: Contrast) -> PerceptualColor { evaluation.solve(minimum, from: color, in: gamut, toward: direction).color }
        func ink(_ role: SolvedColorScheme.Role, from seed: PerceptualColor, apartFrom others: [Sight] = []) -> PerceptualColor {
            let level = minimum(role)
            do throws(UnreachableAppearance) {
                return try configuration.variant == .monochrome ? readable(seed.withAlpha(1), level) : reconstructed(seed, level, toward: limit, apartFrom: others, in: evaluation)
            } catch { return readable(seed.withAlpha(1), level) }
        }

        let threshold = readable(canvas, minimum(.controlBorder))
        let muted = readable(canvas, minimum(.muted))
        let foreground = readable(contrasting, minimum(.primary))
        let edge = ink(.borderAccent, from: seeds.accent)
        let farthest = surfaces.max { lhs, rhs in viewing.distance(from: canvas, to: lhs) < viewing.distance(from: canvas, to: rhs) } ?? canvas
        let scrimDistance = viewing.distance(from: canvas, to: threshold)
        let scrim = firstAccepted(from: 0, to: 1, along: black.withAlpha) { overlay in
            viewing.distance(from: overlay.composited(over: canvas), to: overlay.composited(over: foreground)) <= scrimDistance
        }
        let separates = configuration.variant != .monochrome && configuration.policy.statusSeparation > 0
        let statuses = SolvedColorScheme.Role.statuses.reduce(into: [(role: SolvedColorScheme.Role, color: PerceptualColor, sight: Sight?)]()) { solved, role in
            let color = ink(role, from: seeds.color(of: role) ?? contrasting, apartFrom: solved.compactMap(\.sight))
            solved.append((role, color, separates ? Sight(color) : nil))
        }
        let solid: [SolvedColorScheme.Role: PerceptualColor] = [
            .primary: foreground, .secondary: readable(foreground.mixed(with: muted), minimum(.secondary)), .muted: muted, .accent: ink(.accent, from: seeds.accent),
            .disabled: minimum(.disabled) == minimum(.controlBorder) ? threshold : readable(canvas, minimum(.disabled)), .controlBorder: threshold,
            .borderFocused: minimum(.borderFocused) == minimum(.borderAccent) ? edge : ink(.borderFocused, from: seeds.accent), .borderAccent: edge,
            .borderDestructive: ink(.borderDestructive, from: seeds.destructive), .scrim: scrim ?? black, .shadow: overlay(.shadow, over: surfaces)
        ]
        let inks = solid.merging(statuses.map { status in (status.role, status.color) }) { _, status in status }
        let borders = configuration.policy.borderStrength.map { role, strength in (role, farthest.mixed(with: threshold, ratio: strength).gamutMapped(to: gamut)) }
        let states = SolvedColorScheme.Role.fills.flatMap { fill in
            let rest = inks[fill.rest] ?? canvas
            let solved = rest.fillStates(minimum(fill.label), foreground: contrasting, canvas: canvas, in: gamut, view: viewing.corresponding) { isDarker in
                rest.adjusted(in: gamut) { color in color.lightness = isDarker ? 0 : 1 }
            } step: { role, target in
                step(from: rest, toward: target, by: configuration.separation(of: role) ?? 0)
            }
            return [(fill.label, solved.label.color), (fill.rest, rest), (fill.hover, solved.hover), (fill.pressed, solved.pressed)]
        }

        let colors = painted.merging(inks) { _, ink in ink }.merging(borders + states) { _, state in state }
        let changed = painted.contains { role, paint in colors[role] != paint }
        let final = changed ? Backdrops(colors, viewing: viewing) : backdrops
        return SolvedColorScheme.Palette(derivation: self, colors: colors, backdrops: final, threshold: threshold)
    }

    private func reconstructed(
        _ seed: PerceptualColor, _ minimum: Contrast, toward limit: Double, apartFrom others: [Sight], in evaluation: Contrast.Evaluation
    ) throws(UnreachableAppearance) -> PerceptualColor {
        let (target, magnitudes) = (reference.project(seed), 0..<Double.infinity)
        try UnreachableAppearance.require(all(abs(target.axis) .<= 1) && magnitudes.contains(target.lightness) && magnitudes.contains(target.colorfulness), UnreachableAppearance())
        let gap = configuration.policy.statusSeparation * configuration.distinction
        var known: [Double: PerceptualColor] = [:]

        func curve(_ lightness: Double) throws(UnreachableAppearance) -> PerceptualColor {
            switch known[lightness] {
            case let color?: return color
            case nil:
                let color = lightness == 0 ? black : viewing.inverted(.lightness(lightness), .colorfulness(target.colorfulness), axis: target.axis, in: gamut)
                known[lightness] = color
                return try UnreachableAppearance.require(color, or: UnreachableAppearance())
            }
        }
        func readable() throws(UnreachableAppearance) -> PerceptualColor {
            switch try firstAccepted(from: target.lightness, to: limit, along: curve, where: { color in evaluation.margin(of: color, minimum) >= 1 }) {
            case let color?: color
            case nil: try evaluation.solve(minimum, from: target.lightness, toward: limit, along: curve).solution.color
            }
        }
        func distinction(_ color: PerceptualColor) -> Double {
            let sight = Sight(color)
            return (others.lazy.map { other in sight.distance(to: other) }.min() ?? .infinity) / gap
        }

        let joint = try gap > 0 && !others.isEmpty ? evaluation.solve(minimum, from: target.lightness, toward: limit, distinction: distinction, along: curve) : nil
        return switch joint {
        case let joint? where joint.rank >= 1: joint.solution.color
        default: try readable()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func isDistinct(_ distance: Double, by minimum: Double) -> Bool { distance + 1e-9 >= minimum }

extension PerceptualColor {
    package func fillStates(
        _ minimum: Contrast, foreground: Self, canvas: Self, label: Self? = nil, in gamut: Gamut, view: @escaping (Self) -> Self = \.self,
        fallback: (Bool) -> Self = { isDarker in isDarker ? .black : .white }, step: (SolvedColorScheme.Role, Self) -> Self
    ) -> (label: Contrast.Solution, hover: Self, pressed: Self, ink: Self) {
        let rest = Contrast.Evaluation(backdrops: [self], view: view)
        let ink = label ?? (rest.margin(of: foreground, minimum) > rest.margin(of: canvas, minimum) ? foreground : canvas)
        let held = step(.pressed, ink)
        let holds = ink.meets(minimum, against: [held], view: view)
        let target = holds ? ink : fallback(ink.luminance > luminance)
        let (hover, pressed) = (step(.hover, target), holds ? held : step(.pressed, target))
        let evaluation = Contrast.Evaluation(backdrops: [self, hover, pressed], view: view)
        let solution = label.map { label in Contrast.Solution(color: label, margin: evaluation.margin(of: label, minimum)) } ?? evaluation.solve(minimum, from: ink, in: gamut)
        return (solution, hover, pressed, ink)
    }
}
