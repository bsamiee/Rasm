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
        public static let colorBlindSafe: Self = {
            func color(_ red: Double, _ green: Double, _ blue: Double) -> PerceptualColor { PerceptualColor(gamut: .sRGB, encoded: SIMD3(red, green, blue) / Double(UInt8.max)) }
            return Self(accent: color(0, 114, 178), success: color(0, 158, 115), warning: color(230, 159, 0), destructive: color(213, 94, 0), info: color(86, 180, 233))
        }()

        public var light: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.96, chroma: 0.008, hue: 260))
        public var dark: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.15, chroma: 0.008, hue: 260))
        public var accent: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.18, hue: 32))
        public var success: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.16, hue: 148))
        public var warning: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.70, chroma: 0.16, hue: 80))
        public var destructive: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.58, chroma: 0.20, hue: 25))
        public var info: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.16, hue: 245))

        public subscript(canvas mode: Mode) -> PerceptualColor {
            get {
                switch mode {
                case .light: light
                case .dark: dark
                }
            }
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
            let (canvas, ink): ((inout PerceptualColor.OKLCH) -> Void, (inout PerceptualColor.OKLCH) -> Void) =
                switch variant {
                case .fidelity: ({ _ in }, { _ in })
                case .tonal: ({ color in color.hue = accent.oklch.hue ?? color.hue }, { _ in })
                case .vibrant: ({ _ in }, { color in color.chroma = .greatestFiniteMagnitude })
                case .monochrome: ({ color in color.chroma = 0 }, { color in color.chroma = 0 })
                }
            return Self(
                light: light.adjusted(in: gamut, canvas).withAlpha(1), dark: dark.adjusted(in: gamut, canvas).withAlpha(1), accent: accent.adjusted(in: gamut, ink),
                success: success.adjusted(in: gamut, ink), warning: warning.adjusted(in: gamut, ink), destructive: destructive.adjusted(in: gamut, ink), info: info.adjusted(in: gamut, ink))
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

        public func separation(of role: Role, from ground: Role = .canvas) -> Double? {
            role == ground ? nil : policy.separation[role].map { steps in max(0, steps) * distinction } ?? (Role.surfaces.contains(role) ? distinction : nil)
        }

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

    public static let `default`: Self = {
        switch Result(catching: { () throws(ColorError) in try Self() }) {
        case .success(let scheme): scheme
        case .failure(let error): preconditionFailure("Default color scheme failed verification: \(error)")
        }
    }()

    public let configuration: Configuration
    public let light: Appearance
    public let dark: Appearance

    public init(_ configuration: Configuration = Configuration(), adjusting modes: Set<Mode> = Set(Mode.allCases)) throws(ColorError) {
        var bounded = configuration
        bounded.distinction = max(PerceptualColor.jnd, configuration.distinction)
        let initial = Self(deriving: bounded)
        let failed = Set(initial.shortfalls.map(\.mode))
        let order = Mode.allCases.filter(modes.contains).sorted { lhs, rhs in !failed.contains(lhs) && failed.contains(rhs) }
        self = try failed.isEmpty ? initial : order.isEmpty ? initial.verified() : initial.corrected(order)
    }

    private init(deriving configuration: Configuration) {
        let derivations = Derivation.modes(of: configuration)
        let (light, dark) = (derivations.light.solved(), derivations.dark.solved())
        let gap = configuration.policy.chartSeparation * configuration.distinction
        let keys = 0..<max(0, configuration.policy.chartCandidateLimit)
        func admitted(_ tone: Contrast.Solution, apartFrom others: some Sequence<Sight>) -> (color: PerceptualColor, sight: Sight?)? {
            let sight = tone.isMet && gap > 0 ? Sight(tone.color) : nil
            let distinct = sight.map { sight in others.allSatisfy { other in sight.distance(to: other) >= gap } } ?? true
            return tone.isMet && distinct ? (tone.color, sight) : nil
        }
        let start = (keys: keys.makeIterator(), misses: 0, accepted: [(light: Sight, dark: Sight)]())
        let attempts = sequence(state: start) { state -> (key: Int, light: PerceptualColor, dark: PerceptualColor)?? in
            switch state.misses < derivations.light.levels.count ? state.keys.next() : nil {
            case nil: return nil
            case let key?:
                let bright = admitted(light.candidate(key), apartFrom: state.accepted.lazy.map(\.light))
                let pair = bright.flatMap { bright in admitted(dark.candidate(key), apartFrom: state.accepted.lazy.map(\.dark)).map { dim in (bright, dim) } }
                state.misses = pair == nil ? state.misses + 1 : 0
                return .some(
                    pair.map { bright, dim in
                        switch (bright.sight, dim.sight) {
                        case (let light?, let dark?): state.accepted.append((light, dark))
                        default: break
                        }
                        return (key, bright.color, dim.color)
                    })
            }
        }
        let chart = Array(attempts.compacted())
        self.configuration = configuration
        self.light = light.appearance(chart: OrderedDictionary(uniqueKeysWithValues: chart.lazy.map { entry in (entry.key, entry.light) }))
        self.dark = dark.appearance(chart: OrderedDictionary(uniqueKeysWithValues: chart.lazy.map { entry in (entry.key, entry.dark) }))
    }

    public subscript(mode: Mode) -> Appearance {
        switch mode {
        case .light: light
        case .dark: dark
        }
    }

    // --- [CORRECTION]

    private func corrected(_ modes: [Mode]) throws(ColorError) -> Self {
        let seeds = configuration.seeds
        let extreme = modes.reduce(configuration) { held, mode in held.replacing(seeds[canvas: mode].adjusted(in: configuration.gamut) { color in color.lightness = mode == .light ? 1 : 0 }, for: mode)
        }
        return try modes.reduce(Self(deriving: extreme).verified()) { held, mode in held.restored(mode, to: seeds[canvas: mode]) }
    }

    private func restored(_ mode: Mode, to original: PerceptualColor) -> Self {
        let (first, last) = (original.oklch.lightness, configuration.seeds[canvas: mode].oklch.lightness)
        func moved(_ lightness: Double) -> Configuration {
            configuration.replacing(lightness == first ? original : original.adjusted(in: configuration.gamut) { color in color.lightness = lightness }, for: mode)
        }
        func trial(_ lightness: Double) -> Self { Self(deriving: moved(lightness)) }
        func hosted() -> Self {
            let start =
                firstAccepted(from: first, to: last) { lightness in
                    lightness
                } where: { lightness in
                    Derivation.areFeasible(in: moved(lightness))
                } ?? first
            let nearest = trial(start)
            return nearest.isVerified ? nearest : refined(from: start, to: (last, self), along: trial) { scheme in scheme.isVerified }
        }
        let exact = trial(first)
        return exact.isVerified ? exact : hosted()
    }

    // --- [VERIFICATION]

    package var statusFindings: [Finding] {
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

    private var isVerified: Bool { shortfalls.allSatisfy { _ in false } }
    private var shortfalls: some Sequence<Finding> {
        let levels = configuration.chartContrast
        return Mode.allCases.lazy.flatMap { mode in shortfalls(in: mode, levels: levels) }
    }

    private func verified() throws(ColorError) -> Self {
        let findings = shortfalls.sorted { lhs, rhs in lhs.severity > rhs.severity }
        try ColorError.require(findings.isEmpty, .unverified(findings))
        return self
    }

    private func shortfalls(in mode: Mode, levels: [Contrast]) -> some Sequence<Finding> {
        let (appearance, gamut) = (self[mode], configuration.gamut)
        let layers = layered(appearance.colors)
        let backdrops = (roles: layers.map(\.roles), evaluation: Contrast.Evaluation(backdrops: layers.map(\.color), view: appearance.viewing.corresponding))
        let labels = Dictionary(
            uniqueKeysWithValues: Role.fills.map { fill in
                let states = [fill.rest, fill.hover, fill.pressed]
                return (fill.label, (roles: states.map { role in [role] }, evaluation: Contrast.Evaluation(backdrops: states.map { role in appearance[role] }, view: appearance.viewing.corresponding)))
            })
        let targets =
            Role.allCases.map { role in (target: Finding.Target.role(role), color: appearance[role], minimum: configuration.contrast(of: role) ?? Contrast(), behind: labels[role] ?? backdrops) }
            + appearance.series(at: levels).map { target, color, minimum in (target: target, color: color, minimum: minimum, behind: backdrops) }

        let readable = targets.lazy.flatMap { target, color, minimum, behind in
            behind.evaluation.measurements(of: color, minimum.checks).lazy.filter { reading in !(reading.margin >= 1) }.map { reading in
                Finding(mode: mode, target: target, shortfall: .contrast(on: behind.roles[reading.backdrop], reading.algorithm, measured: abs(reading.measured), minimum: reading.minimum))
            }
        }
        let contained = targets.lazy.compactMap { target, color, _, _ -> Finding? in
            let channels = color.linear(gamut)
            let excess = max(0, -channels.min(), channels.max() - 1)
            return excess > 1e-6 ? Finding(mode: mode, target: target, shortfall: .gamut(gamut, excess: excess)) : nil
        }
        let distinct = product(Role.surfaces + Role.overlays, Role.surfaces).lazy.compactMap { role, ground -> Finding? in
            configuration.separation(of: role, from: ground).flatMap { minimum in
                let distance = appearance.viewing.distance(from: appearance[ground], to: appearance[role].composited(over: appearance[ground]))
                return isDistinct(distance, by: minimum) ? nil : Finding(mode: mode, target: .role(role), shortfall: .distinction(from: ground, measured: distance, minimum: minimum))
            }
        }
        return chain(chain(readable, contained), distinct)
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
    private let coordinates: [SIMD3<Double>]

    init(_ color: PerceptualColor) { coordinates = [color.oklab] + ColorDeficiency.dichromacies.map { deficiency in deficiency.simulate(color).oklab } }

    func distance(to other: Self) -> Double { zip(coordinates, other.coordinates).lazy.map { own, other in simd_distance(own, other) }.min() ?? .infinity }
}

private struct Derivation {
    struct Solution {
        let viewing: ViewingConditions
        let colors: [SolvedColorScheme.Role: PerceptualColor]
        let sequential: [PerceptualColor]
        let diverging: [PerceptualColor]
        let candidate: (Int) -> Contrast.Solution

        func appearance(chart: OrderedDictionary<Int, PerceptualColor>) -> SolvedColorScheme.Appearance {
            SolvedColorScheme.Appearance(viewing: viewing, colors: colors, chart: chart, sequential: sequential, diverging: diverging)
        }
    }

    private struct UnreachableAppearance: Error {}

    let configuration: SolvedColorScheme.Configuration
    let levels: [Contrast]
    let seeds: SolvedColorScheme.Seeds
    let canvas: PerceptualColor
    let contrasting: PerceptualColor
    let viewing: ViewingConditions
    let reference: ViewingConditions

    private var gamut: Gamut { configuration.gamut }
    private var isLight: Bool { canvas.luminance > contrasting.luminance }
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
                    ? seed : seed.withContrast(minimum(source), against: surfaces, in: gamut, toward: isLight ? .darker : .lighter, view: viewing.corresponding).color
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

    // --- [SURFACES]

    private func arranged() -> (colors: [SolvedColorScheme.Role: PerceptualColor], isFeasible: Bool) {
        let (extreme, opposite) = isLight ? (black, white) : (white, black)
        let surfaces = SolvedColorScheme.Role.surfaces
        let labels = Set(SolvedColorScheme.Role.fills.map(\.label))
        let minimums = configuration.policy.contrast.keys.filter { role in !labels.contains(role) }.map(minimum) + levels
        let gap = product(surfaces, surfaces).compactMap { role, ground in configuration.separation(of: role, from: ground) }.max() ?? configuration.distinction
        let strictest = Contrast(wcag21: minimums.compactMap(\.wcag21).max(), apca: minimums.compactMap(\.apca).max())
        func isReadable(_ ground: PerceptualColor) -> Bool {
            extreme.meets(strictest, against: [ground] + SolvedColorScheme.Role.overlays.map { role in overlay(role, over: [ground]).composited(over: ground) }, view: viewing.corresponding)
        }
        func isApart(_ color: PerceptualColor, from others: some Sequence<PerceptualColor>) -> Bool { others.allSatisfy { other in isDistinct(viewing.distance(from: other, to: color), by: gap) } }
        func isFeasible(_ colors: [SolvedColorScheme.Role: PerceptualColor]) -> Bool {
            let ordered = surfaces.compactMap { role in colors[role] }
            return ordered.indexed().allSatisfy { index, ground in isReadable(ground) && isApart(ground, from: ordered[..<index]) }
        }
        func surface(_ count: Int, from start: PerceptualColor? = nil, toward end: PerceptualColor) -> PerceptualColor { step(from: start ?? canvas, toward: end, by: Double(count) * gap) }

        let layouts = (0..<planes.count).reversed().lazy.map { turning in
            let flat = planes.enumerated().map { index, role in (role, index <= turning ? surface(index, toward: contrasting) : surface(index - turning, toward: opposite)) }
            let lightest = flat.lazy.map(\.1).max { lhs, rhs in lhs.luminance < rhs.luminance } ?? canvas
            return Dictionary(uniqueKeysWithValues: flat + raised.enumerated().map { index, role in (role, surface(index + 1, from: lightest, toward: white)) })
        }
        return layouts.first(where: isFeasible).map { colors in (colors, true) }
            ?? {
                let ends = [contrasting, opposite] + [contrasting, opposite].flatMap(apexes)
                let origin = surface(0, toward: contrasting)
                let placed = surfaces.dropFirst().reduce(into: [(ray: -1, color: origin)]) { placed, _ in
                    func candidate(_ ray: Int) -> (ray: Int, color: PerceptualColor) { (ray, surface(placed.count { place in place.ray == ray } + 1, toward: ends[ray])) }
                    let next = ends.indices.firstNonNil { ray -> (ray: Int, color: PerceptualColor)? in
                        let choice = candidate(ray)
                        return isReadable(choice.color) && isApart(choice.color, from: placed.lazy.map(\.color)) ? choice : nil
                    }
                    placed.append(next ?? candidate(ends.startIndex))
                }
                let colors = Dictionary(uniqueKeysWithValues: zip(surfaces, placed.lazy.map(\.color)))
                return (colors, isFeasible(colors))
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

    // --- [INKS]

    func solved() -> Solution {
        let (direction, extreme): (Contrast.Direction, PerceptualColor) = isLight ? (.darker, black) : (.lighter, white)
        let arranged = arranged().colors
        let surfaces = SolvedColorScheme.Role.surfaces.compactMap { role in arranged[role] }
        let painted = arranged.merging(SolvedColorScheme.Role.overlays.map { role in (role, overlay(role, over: surfaces)) }) { ground, _ in ground }
        let evaluation = Contrast.Evaluation(backdrops: layered(painted).map(\.color), view: viewing.corresponding)
        let limit = viewing.correlates(of: extreme).lightness

        func readable(_ color: PerceptualColor, _ minimum: Contrast) -> PerceptualColor { evaluation.solve(minimum, from: color, in: gamut, toward: direction).color }
        func ink(_ role: SolvedColorScheme.Role, from seed: PerceptualColor, apartFrom others: [Sight] = []) -> PerceptualColor {
            let level = minimum(role)
            let appearance = configuration.variant == .monochrome ? nil : try? reconstructed(seed, level, toward: limit, apartFrom: others, in: evaluation)
            return appearance ?? readable(seed.withAlpha(1), level)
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

        let policy = configuration.policy
        func turned(_ degrees: Double) -> PerceptualColor { seeds.accent.adjusted(in: gamut) { color in color.hue = color.hue.map { hue in hue + degrees } } }
        func arm(_ seed: PerceptualColor, over floor: Contrast) -> [PerceptualColor] {
            let ends = evaluation.tones(Array([levels.first, levels.last].compacted().uniqued()), from: seed, in: gamut).map(\.color).sorted { lhs, rhs in
                viewing.distance(from: canvas, to: lhs) < viewing.distance(from: canvas, to: rhs)
            }
            let count = policy.chartContrast.count
            let isOpaque = ends.allSatisfy { color in color.alpha == 1 }
            let samples =
                isOpaque
                ? (0..<count).map { index in ends[0].mixed(with: ends[ends.count - 1], ratio: ends.count > 1 ? Double(index) / Double(count - 1) : 0) }
                : ColorGradient(colors: ends, interpolation: .oklab).evenlySpaced(count)
            return samples.map { color in readable(color, floor) }
        }
        let sequential = levels.first.map { floor in arm(seeds.accent, over: floor) } ?? []
        let diverging = levels.first.map { floor in arm(turned(policy.divergingHueTurn), over: floor).reversed() + [readable(threshold, floor)] + sequential } ?? []
        return Solution(viewing: viewing, colors: painted.merging(inks) { _, ink in ink }.merging(borders + states) { _, state in state }, sequential: sequential, diverging: diverging) { key in
            evaluation.tones([levels[key % levels.count]], from: turned(Double(key) * policy.chartHueTurn), in: gamut)[0]
        }
    }

    private func reconstructed(
        _ seed: PerceptualColor, _ minimum: Contrast, toward limit: Double, apartFrom others: [Sight], in evaluation: Contrast.Evaluation
    ) throws(UnreachableAppearance) -> PerceptualColor {
        let (target, magnitudes) = (reference.correlates(of: seed), 0..<Double.infinity)
        try UnreachableAppearance.require(target.hue.isFinite && magnitudes.contains(target.lightness) && magnitudes.contains(target.colorfulness), UnreachableAppearance())
        let gap = configuration.policy.statusSeparation * configuration.distinction
        var known: [Double: PerceptualColor] = [:]

        func fitted(_ lightness: Double) throws(UnreachableAppearance) -> PerceptualColor {
            func color(_ colorfulness: Double) -> PerceptualColor? { viewing.color(.lightness(lightness), .colorfulness(colorfulness), .angle(target.hue)) }
            func fits(_ color: PerceptualColor?) -> Bool { color?.inGamut(gamut) == true }
            let requested = lightness == 0 ? black : color(target.colorfulness)
            let nearest: PerceptualColor? =
                if fits(requested) || target.colorfulness == 0 { requested } else {
                    switch color(0) {
                    case let neutral where fits(neutral): refined(from: target.colorfulness, to: (0, neutral), along: color, where: fits)
                    case let neutral: neutral
                    }
                }
            return try UnreachableAppearance.require(nearest, or: UnreachableAppearance()).gamutMapped(to: gamut)
        }
        func curve(_ lightness: Double) throws(UnreachableAppearance) -> PerceptualColor {
            let color =
                switch known[lightness] {
                case let color?: color
                case nil: try fitted(lightness)
                }
            known[lightness] = color
            return color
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

private func layered(_ colors: [SolvedColorScheme.Role: PerceptualColor]) -> [(roles: [SolvedColorScheme.Role], color: PerceptualColor)] {
    SolvedColorScheme.Role.surfaces.flatMap { ground in
        let base = colors[ground] ?? .clear
        return [([ground], base)] + SolvedColorScheme.Role.overlays.map { overlay in ([overlay, ground], (colors[overlay] ?? .clear).composited(over: base)) }
    }
}
