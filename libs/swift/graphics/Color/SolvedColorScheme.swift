internal import Algorithms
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

        public init(canvas: PerceptualColor) { self = PerceptualColor.white.margin(.text, against: [canvas]) > PerceptualColor.black.margin(.text, against: [canvas]) ? .dark : .light }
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

        package static let grounds = planes + raised
        package static let washes: [Self] = [.hover, .pressed, .highlight, .selected, .destructiveSurface, .disabledSurface]
        package static let fills: [(label: Self, rest: Self, hover: Self, pressed: Self)] = [
            (.primaryForeground, .primary, .primaryHover, .primaryPressed), (.accentForeground, .accent, .accentHover, .accentPressed),
            (.destructiveForeground, .destructive, .destructiveHover, .destructivePressed)
        ]
    }

    @MemberwiseInit(.public) public struct Seeds: Codable, Hashable, Sendable {
        public var light: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.96, chroma: 0.008, hue: 260))
        public var dark: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.15, chroma: 0.008, hue: 260))
        public var accent: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.18, hue: 32))
        public var success: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.16, hue: 148))
        public var warning: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.70, chroma: 0.16, hue: 80))
        public var destructive: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.58, chroma: 0.20, hue: 25))
        public var info: PerceptualColor = PerceptualColor(oklch: .init(lightness: 0.60, chroma: 0.16, hue: 245))

        public static let colorBlindSafe: Self = {
            func color(_ red: Double, _ green: Double, _ blue: Double) -> PerceptualColor { PerceptualColor(gamut: .sRGB, encoded: SIMD3(red, green, blue) / Double(UInt8.max)) }
            return Self(accent: color(0, 114, 178), success: color(0, 158, 115), warning: color(230, 159, 0), destructive: color(213, 94, 0), info: color(86, 180, 233))
        }()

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
                light: light.adjusted(in: gamut, canvas), dark: dark.adjusted(in: gamut, canvas), accent: accent.adjusted(in: gamut, ink), success: success.adjusted(in: gamut, ink),
                warning: warning.adjusted(in: gamut, ink), destructive: destructive.adjusted(in: gamut, ink), info: info.adjusted(in: gamut, ink))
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

        public func contrast(of role: Role) -> Contrast? { policy.contrast[role]?.promoted(for: contrast, through: policy.promotion) }

        public func separation(of role: Role, from ground: Role = .canvas) -> Double? {
            role == ground ? nil : policy.separation[role].map { steps in max(0, steps) * distinction } ?? (Role.grounds.contains(role) ? distinction : nil)
        }

        fileprivate var chartContrast: [Contrast] { Array(policy.chartContrast.lazy.map { minimum in minimum.promoted(for: contrast, through: policy.promotion) }.uniqued()) }
    }

    public struct Appearance: Codable, Hashable, Sendable {
        public let viewing: ViewingConditions
        public let colors: [Role: PerceptualColor]
        public let chart: OrderedDictionary<Int, PerceptualColor>
        public let sequential: [PerceptualColor]
        public let diverging: [PerceptualColor]

        public subscript(role: Role) -> PerceptualColor { colors[role] ?? .clear }

        fileprivate var series: [(Finding.Target, PerceptualColor)] {
            chart.map { index, color in (.categorical(index), color) } + sequential.enumerated().map { index, color in (.sequential(index), color) }
                + diverging.enumerated().map { index, color in (.diverging(index), color) }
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
            case .contrast(_, _, let measured, let minimum), .distinction(_, let measured, let minimum): 1 - measured / minimum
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

    // --- [DERIVATION]

    public init(_ configuration: Configuration = Configuration(), adjusting modes: Set<Mode> = Set(Mode.allCases)) throws(ColorError) {
        var bounded = configuration
        bounded.distinction = max(configuration.distinction, PerceptualColor.jnd)
        let initial = Self(deriving: bounded)
        let failed = Set(initial.shortfalls.map(\.mode))
        let order = Mode.allCases.filter(modes.contains).sorted { lhs, rhs in !failed.contains(lhs) && failed.contains(rhs) }
        self = try failed.isEmpty ? initial : initial.corrected(order)
    }

    private init(deriving configuration: Configuration) {
        let derivations = Derivation.modes(of: configuration)
        let (light, dark) = (derivations.light.solved(), derivations.dark.solved())
        let floor = configuration.policy.chartSeparation * configuration.distinction
        let limit = configuration.chartContrast.count
        let search = sequence(first: (accepted: [(index: Int, light: PerceptualColor, dark: PerceptualColor)](), misses: 0, index: 0)) { state in
            let (bright, dim) = (light.candidate(state.index), dark.candidate(state.index))
            return bright.isMet && dim.isMet && isToldApart(bright.color, from: state.accepted.lazy.map(\.light), by: floor) && isToldApart(dim.color, from: state.accepted.lazy.map(\.dark), by: floor)
                ? (state.accepted + [(state.index, bright.color, dim.color)], 0, state.index + 1) : (state.accepted, state.misses + 1, state.index + 1)
        }
        let chart = search.first { state in state.index >= configuration.policy.chartCandidateLimit || state.misses >= limit }?.accepted ?? []
        self.configuration = configuration
        self.light = light.appearance(chart: OrderedDictionary(uniqueKeysWithValues: chart.lazy.map { index, color, _ in (index, color) }))
        self.dark = dark.appearance(chart: OrderedDictionary(uniqueKeysWithValues: chart.lazy.map { index, _, color in (index, color) }))
    }

    private func corrected(_ modes: [Mode]) throws(ColorError) -> Self {
        func scheme(_ seeds: Seeds) -> Self {
            var next = configuration
            next.seeds = seeds
            return Self(deriving: next)
        }
        func replacing(_ color: PerceptualColor, for mode: Mode, in seeds: Seeds) -> Seeds {
            var next = seeds
            next[canvas: mode] = color
            return next
        }
        let (seeds, gamut) = (configuration.seeds, configuration.gamut)
        let extremes = modes.reduce(seeds) { held, mode in replacing(seeds[canvas: mode].adjusted(in: gamut) { color in color.lightness = mode == .light ? 1 : 0 }, for: mode, in: held) }
        let feasible = try scheme(extremes).verified()
        let nearest = modes.reduce(feasible.configuration.seeds) { held, mode in
            let (start, end) = (seeds[canvas: mode], held[canvas: mode])
            let (first, last) = (start.oklch.lightness, end.oklch.lightness)
            func canvas(_ lightness: Double) -> PerceptualColor {
                switch lightness {
                case first: start
                case last: end
                default: start.adjusted(in: gamut) { color in color.lightness = lightness }
                }
            }
            func isVerified(_ color: PerceptualColor) -> Bool { scheme(replacing(color, for: mode, in: held)).isVerified }
            func holdsGrounds(_ color: PerceptualColor) -> Bool {
                var next = configuration
                next.seeds = replacing(color, for: mode, in: held)
                let derivations = Derivation.modes(of: next)
                return derivations.light.arranged().isFeasible && derivations.dark.arranged().isFeasible
            }
            return isVerified(start)
                ? replacing(start, for: mode, in: held)
                : {
                    let hosted = firstAccepted(from: first, to: last, along: canvas, where: holdsGrounds)?.oklch.lightness ?? first
                    return replacing(firstAccepted(from: hosted, to: last, along: canvas, where: isVerified) ?? end, for: mode, in: held)
                }()
        }
        return try scheme(nearest).verified()
    }

    private func verified() throws(ColorError) -> Self {
        let findings = shortfalls.sorted { lhs, rhs in lhs.severity > rhs.severity }
        return switch findings.first {
        case .some: throw .unverified(findings)
        case nil: self
        }
    }

    // --- [LOOKUPS]

    public subscript(mode: Mode) -> Appearance {
        switch mode {
        case .light: light
        case .dark: dark
        }
    }

    // --- [VERIFICATION]

    private var isVerified: Bool { shortfalls.allSatisfy { _ in false } }

    private var shortfalls: some Sequence<Finding> { Mode.allCases.lazy.flatMap { mode in shortfalls(in: mode) } }

    private func shortfalls(in mode: Mode) -> some Sequence<Finding> {
        let (appearance, gamut) = (self[mode], configuration.gamut)
        let layers = layered(appearance.colors)
        let backdrops = (roles: layers.map(\.roles), evaluation: Contrast.Evaluation(backdrops: layers.map(\.color), view: appearance.viewing.corresponding))
        let labels = Dictionary(
            uniqueKeysWithValues: Role.fills.map { fill in
                let states = [fill.rest, fill.hover, fill.pressed]
                return (fill.label, (roles: states.map { role in [role] }, evaluation: Contrast.Evaluation(backdrops: states.map { role in appearance[role] }, view: appearance.viewing.corresponding)))
            })
        let chartFloor = configuration.chartContrast.first ?? Contrast()
        let targets =
            Role.allCases.map { role in (target: Finding.Target.role(role), color: appearance[role], minimum: configuration.contrast(of: role) ?? Contrast(), behind: labels[role] ?? backdrops) }
            + appearance.series.map { target, color in (target: target, color: color, minimum: chartFloor, behind: backdrops) }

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
        let distinct = product(Role.grounds + Role.washes, Role.grounds).lazy.compactMap { role, ground -> Finding? in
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

    let configuration: SolvedColorScheme.Configuration
    let seeds: SolvedColorScheme.Seeds
    let canvas: PerceptualColor
    let pole: PerceptualColor
    let viewing: ViewingConditions
    let reference: ViewingConditions

    static func modes(of configuration: SolvedColorScheme.Configuration) -> (light: Self, dark: Self) {
        let seeds = configuration.seeds.tuned(for: configuration.variant, in: configuration.gamut)
        let light = configuration.viewing[.light] ?? ViewingConditions.sRGB.surrounded(by: seeds.light)
        let dark = configuration.viewing[.dark] ?? ViewingConditions.sRGB.surrounded(by: seeds.dark)
        return (
            Self(configuration: configuration, seeds: seeds, canvas: seeds.light, pole: seeds.dark, viewing: light, reference: light),
            Self(configuration: configuration, seeds: seeds, canvas: seeds.dark, pole: seeds.light, viewing: dark, reference: light)
        )
    }

    private var gamut: Gamut { configuration.gamut }
    private var isLight: Bool { canvas.luminance > pole.luminance }
    private var black: PerceptualColor { PerceptualColor(gamut: gamut, linear: .zero) }
    private var white: PerceptualColor { PerceptualColor(gamut: gamut, linear: .one) }

    private func minimum(_ role: SolvedColorScheme.Role) -> Contrast { configuration.contrast(of: role) ?? Contrast() }

    private func wash(_ role: SolvedColorScheme.Role, over grounds: [PerceptualColor]) -> PerceptualColor {
        let distance = configuration.separation(of: role) ?? 0
        let ink = configuration.policy.inks[role].flatMap { source in
            seeds.color(of: source).map { seed in
                grounds.allSatisfy { ground in isDistinct(viewing.distance(from: ground, to: seed), by: distance) }
                    ? seed : seed.withContrast(minimum(source), against: grounds, in: gamut, toward: isLight ? .darker : .lighter, view: viewing.corresponding).color
            }
        }
        return viewing.wash(ink ?? (role == .shadow ? black : pole), over: grounds, minimumDistance: distance)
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

    // --- [GROUNDS]

    func arranged() -> (colors: [SolvedColorScheme.Role: PerceptualColor], isFeasible: Bool) {
        let (extreme, opposite) = isLight ? (black, white) : (white, black)
        let grounds = SolvedColorScheme.Role.grounds
        let labels = Set(SolvedColorScheme.Role.fills.map(\.label))
        let minimums = configuration.policy.contrast.keys.filter { role in !labels.contains(role) }.map(minimum) + configuration.chartContrast
        let gap = product(grounds, grounds).compactMap { role, ground in configuration.separation(of: role, from: ground) }.max() ?? configuration.distinction
        let strictest = Contrast(wcag21: minimums.compactMap(\.wcag21).max(), apca: minimums.compactMap(\.apca).max())
        func isReadable(_ ground: PerceptualColor) -> Bool {
            extreme.meets(strictest, against: [ground] + SolvedColorScheme.Role.washes.map { role in wash(role, over: [ground]).composited(over: ground) }, view: viewing.corresponding)
        }
        func isApart(_ color: PerceptualColor, from others: some Sequence<PerceptualColor>) -> Bool { others.allSatisfy { other in isDistinct(viewing.distance(from: other, to: color), by: gap) } }
        func isFeasible(_ colors: [SolvedColorScheme.Role: PerceptualColor]) -> Bool {
            let ordered = grounds.compactMap { role in colors[role] }
            return ordered.indexed().allSatisfy { index, ground in isReadable(ground) && isApart(ground, from: ordered[..<index]) }
        }
        func rung(_ count: Int, from start: PerceptualColor? = nil, toward end: PerceptualColor) -> PerceptualColor { step(from: start ?? canvas, toward: end, by: Double(count) * gap) }

        let layouts = (0..<planes.count).reversed().lazy.map { poleward in
            let flat = planes.enumerated().map { index, role in (role, index <= poleward ? rung(index, toward: pole) : rung(index - poleward, toward: opposite)) }
            let lightest = flat.lazy.map(\.1).max { lhs, rhs in lhs.luminance < rhs.luminance } ?? canvas
            return Dictionary(uniqueKeysWithValues: flat + raised.enumerated().map { index, role in (role, rung(index + 1, from: lightest, toward: white)) })
        }
        return layouts.first(where: isFeasible).map { colors in (colors, true) }
            ?? {
                let ends = [pole, opposite] + [pole, opposite].flatMap(apexes)
                let origin = rung(0, toward: pole)
                let placed = grounds.dropFirst().reduce(into: [(ray: -1, color: origin)]) { placed, _ in
                    func candidate(_ ray: Int) -> (ray: Int, color: PerceptualColor) { (ray, rung(placed.count { place in place.ray == ray } + 1, toward: ends[ray])) }
                    let next = ends.indices.firstNonNil { ray -> (ray: Int, color: PerceptualColor)? in
                        let choice = candidate(ray)
                        return isReadable(choice.color) && isApart(choice.color, from: placed.lazy.map(\.color)) ? choice : nil
                    }
                    placed.append(next ?? candidate(ends.startIndex))
                }
                let colors = Dictionary(uniqueKeysWithValues: zip(grounds, placed.lazy.map(\.color)))
                return (colors, isFeasible(colors))
            }()
    }

    private func apexes(toward end: PerceptualColor) -> [PerceptualColor] {
        let origin = viewing.veiled(canvas).oklab
        let tint = viewing.veiled(pole).oklab - origin
        let span = viewing.veiled(end).oklab - origin
        let direction = SIMD3(0, tint.y, tint.z)
        let across = direction - span * (simd_dot(direction, span) / simd_length_squared(span))
        let height = across * sqrt(0.75 * simd_length_squared(span) / simd_length_squared(across))
        return configuration.variant != .monochrome && hypot(tint.y, tint.z) > 1e-5 && height.sum().isFinite
            ? [height, -height].map { height in viewing.unveiled(PerceptualColor(oklab: origin + span / 2 + height)) } : []
    }

    // --- [INKS]

    func solved() -> Solution {
        let (direction, extreme): (Contrast.Direction, PerceptualColor) = isLight ? (.darker, black) : (.lighter, white)
        let arranged = arranged().colors
        let arrangedColors = SolvedColorScheme.Role.grounds.compactMap { role in arranged[role] }
        let surfaces = arranged.merging(SolvedColorScheme.Role.washes.map { role in (role, wash(role, over: arrangedColors)) }) { ground, _ in ground }
        let behind = layered(surfaces).map(\.color)
        let evaluation = Contrast.Evaluation(backdrops: behind, view: viewing.corresponding)
        let limit = viewing.correlates(of: extreme).lightness
        let statusGap = configuration.policy.statusSeparation * configuration.distinction

        func readable(_ color: PerceptualColor, _ minimum: Contrast) -> PerceptualColor {
            color.withContrast(minimum, against: behind, in: gamut, toward: direction, view: viewing.corresponding).color
        }
        func ink(_ role: SolvedColorScheme.Role, from seed: PerceptualColor, apartFrom others: [PerceptualColor] = []) -> PerceptualColor {
            let target = reference.correlates(of: seed)
            func curve(_ lightness: Double) -> PerceptualColor {
                func color(_ colorfulness: Double) -> PerceptualColor { viewing.color(.lightness(lightness), .colorfulness(colorfulness), .angle(target.hue)) }
                return (firstAccepted(from: target.colorfulness, to: 0, along: color) { color in color.inGamut(gamut) } ?? color(0)).gamutMapped(to: gamut)
            }
            let level = minimum(role)
            return configuration.variant == .monochrome
                ? readable(seed.withAlpha(1), level)
                : firstAccepted(from: target.lightness, to: limit, along: curve) { color in evaluation.margin(of: color, level) >= 1 && isToldApart(color, from: others, by: statusGap) }
                    ?? (others.isEmpty ? evaluation.solve(level, from: target.lightness, toward: [limit], along: curve).color : ink(role, from: seed))
        }
        let threshold = readable(canvas, minimum(.controlBorder))
        let muted = readable(canvas, minimum(.muted))
        let foreground = readable(pole, minimum(.primary))
        let farthest = arrangedColors.max { lhs, rhs in viewing.distance(from: canvas, to: lhs) < viewing.distance(from: canvas, to: rhs) } ?? canvas
        let scrimDistance = viewing.distance(from: canvas, to: threshold)
        let scrim = firstAccepted(from: 0, to: 1, along: black.withAlpha) { veil in viewing.distance(from: veil.composited(over: canvas), to: veil.composited(over: foreground)) <= scrimDistance }
        let edge = ink(.borderAccent, from: seeds.accent)
        let destructive = ink(.destructive, from: seeds.destructive)
        let success = ink(.success, from: seeds.success, apartFrom: [destructive])
        let warning = ink(.warning, from: seeds.warning, apartFrom: [destructive, success])
        let info = ink(.info, from: seeds.info, apartFrom: [destructive, success, warning])
        let inks: [(SolvedColorScheme.Role, PerceptualColor)] = [
            (.secondary, readable(foreground.mixed(with: muted), minimum(.secondary))), (.muted, muted), (.success, success), (.warning, warning), (.info, info),
            (.disabled, minimum(.disabled) == minimum(.controlBorder) ? threshold : readable(canvas, minimum(.disabled))), (.controlBorder, threshold),
            (.borderFocused, minimum(.borderFocused) == minimum(.borderAccent) ? edge : ink(.borderFocused, from: seeds.accent)), (.borderAccent, edge),
            (.borderDestructive, ink(.borderDestructive, from: seeds.destructive)), (.scrim, scrim ?? black), (.shadow, wash(.shadow, over: arrangedColors))
        ]
        let borders = configuration.policy.borderStrength.map { role, strength in (role, farthest.mixed(with: threshold, ratio: strength).gamutMapped(to: gamut)) }
        let rests: [SolvedColorScheme.Role: PerceptualColor] = [.primary: foreground, .accent: ink(.accent, from: seeds.accent), .destructive: destructive]
        let states = SolvedColorScheme.Role.fills.flatMap { fill in
            let rest = rests[fill.rest] ?? canvas
            let solved = rest.fillStates(minimum(fill.label), foreground: pole, canvas: canvas, in: gamut, view: viewing.corresponding) { isDarker in
                rest.adjusted(in: gamut) { color in color.lightness = isDarker ? 0 : 1 }
            } step: { role, target in
                step(from: rest, toward: target, by: configuration.separation(of: role) ?? 0)
            }
            return [(fill.label, solved.label), (fill.rest, rest), (fill.hover, solved.hover), (fill.pressed, solved.pressed)]
        }

        let ladder = configuration.chartContrast
        func turned(_ degrees: Double) -> PerceptualColor { seeds.accent.adjusted(in: gamut) { color in color.hue = color.hue.map { hue in hue + degrees } } }
        func tones(_ seed: PerceptualColor, _ minimums: [Contrast]) -> [Contrast.Solution] { seed.tones(minimums, against: behind, in: gamut, view: viewing.corresponding) }
        func arm(_ seed: PerceptualColor) -> [PerceptualColor] {
            let ends = tones(seed, Array([ladder.first, ladder.last].compacted().uniqued())).map(\.color).sorted { lhs, rhs in
                viewing.distance(from: canvas, to: lhs) < viewing.distance(from: canvas, to: rhs)
            }
            return ColorGradient(colors: ends, interpolation: .oklab).evenlySpaced(max(configuration.policy.chartContrast.count, 1)).map { color in readable(color, ladder[0]) }
        }
        let sequential = arm(seeds.accent)
        return Solution(
            viewing: viewing, colors: surfaces.merging(inks + borders + states) { _, ink in ink }, sequential: sequential,
            diverging: ladder.isEmpty ? [] : arm(turned(configuration.policy.divergingHueTurn)).reversed() + [readable(threshold, ladder[0])] + sequential
        ) { index in tones(turned(Double(index) * configuration.policy.chartHueTurn), [ladder[index % ladder.count]])[0] }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func isDistinct(_ distance: Double, by minimum: Double) -> Bool { distance + 1e-9 >= minimum }

private func isToldApart(_ color: PerceptualColor, from others: some Sequence<PerceptualColor>, by gap: Double) -> Bool {
    others.allSatisfy { other in other.deltaE(to: color) >= gap && !other.isConfusable(with: color, minimumDistance: gap) }
}

private func layered(_ colors: [SolvedColorScheme.Role: PerceptualColor]) -> [(roles: [SolvedColorScheme.Role], color: PerceptualColor)] {
    SolvedColorScheme.Role.grounds.flatMap { ground in
        let base = colors[ground] ?? .clear
        return [([ground], base)] + SolvedColorScheme.Role.washes.map { wash in ([wash, ground], (colors[wash] ?? .clear).composited(over: base)) }
    }
}

extension PerceptualColor {
    package func fillStates(
        _ minimum: Contrast, foreground: Self, canvas: Self, in gamut: Gamut, view: @escaping (Self) -> Self = \.self, fallback: (Bool) -> Self = { isDarker in isDarker ? .black : .white },
        step: (SolvedColorScheme.Role, Self) -> Self
    ) -> (label: Self, hover: Self, pressed: Self) {
        func margin(_ ink: Self, on ground: Self) -> Double { ink.margin(minimum, against: [ground], view: view) }
        let ink = margin(foreground, on: self) > margin(canvas, on: self) ? foreground : canvas
        let held = step(.pressed, ink)
        let holds = margin(ink, on: held) >= 1
        let target = holds ? ink : fallback(ink.luminance > luminance)
        let hover = step(.hover, target)
        let pressed = holds ? held : step(.pressed, target)
        return (ink.withContrast(minimum, against: [self, hover, pressed], in: gamut, view: view).color, hover, pressed)
    }
}
