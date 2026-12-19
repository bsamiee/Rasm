internal import Algorithms
public import Encoding
public import OrderedCollections
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum SchemeVariant: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case fidelity
    case tonal
    case vibrant
    case monochrome

    fileprivate func toward(_ source: PerceptualColor, _ target: PerceptualColor, step: Double, sight: SightModel) -> PerceptualColor {
        switch self {
        case .monochrome where sight.glare > 0 && sight.white != .white && sight.white.oklch.hue != nil:
            let viewed = sight.seen(source)
            return PerceptualColor.solve(
                curve: { ratio in source.mixed(with: target, ratio: ratio, in: .xyzD65) }, accepts: { color in viewed.deltaE(to: sight.seen(color)) >= step }, from: 0, to: 1,
                steps: Double.significandBitCount) ?? target
        default: return sight.toward(source, target, step: step)
        }
    }
}

public enum SchemeMode: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case light
    case dark

    fileprivate var roomTarget: Double {
        switch self {
        case .light: 1.0
        case .dark: 0.0
        }
    }

    fileprivate var seedPath: WritableKeyPath<SchemeSeeds, PerceptualColor> {
        switch self {
        case .light: \.light
        case .dark: \.dark
        }
    }
}

public enum SchemeRoleKey: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case canvas
    case surface
    case panel
    case overlay
    case elevated
    case disabledSurface
    case hover
    case pressed
    case highlight
    case selected
    case dangerSurface
    case foreground
    case secondary
    case muted
    case accent
    case success
    case warning
    case danger
    case info
    case disabled
    case controlBorder
    case borderFocused
    case borderAccent
    case borderDanger
    case inverse
    case foregroundHover
    case foregroundPressed
    case accentForeground
    case accentHover
    case accentPressed
    case dangerForeground
    case dangerHover
    case dangerPressed
    case borderSubtle
    case border
    case scrim
    case shadow
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let groundOrder: [SchemeRoleKey] = [.canvas, .surface, .panel, .overlay, .elevated]
private let planeOrder: [SchemeRoleKey] = [.canvas, .surface, .panel]
private let raisedOrder: [SchemeRoleKey] = [.overlay, .elevated]

private enum WashInkKind {
    case pole
    case accent
    case danger

    func color(pole: PerceptualColor, hues: SchemeSeeds) -> PerceptualColor {
        switch self {
        case .pole: pole
        case .accent: hues.accent
        case .danger: hues.danger
        }
    }
}

private let washSpecs: [(key: SchemeRoleKey, ink: WashInkKind)] = [
    (.hover, .pole), (.pressed, .pole), (.highlight, .accent), (.selected, .accent), (.dangerSurface, .danger), (.disabledSurface, .pole)
]

private let fillGroups: [(label: SchemeRoleKey, rest: SchemeRoleKey, hover: SchemeRoleKey, pressed: SchemeRoleKey)] = [
    (.inverse, .foreground, .foregroundHover, .foregroundPressed), (.accentForeground, .accent, .accentHover, .accentPressed), (.dangerForeground, .danger, .dangerHover, .dangerPressed)
]

// --- [MODELS] --------------------------------------------------------------------------

public struct SchemePolicy: Codable, Hashable, Sendable {
    public static let standard = Self(
        requirements: [
            .foreground: .body, .secondary: .text, .muted: .text, .accent: .text, .success: .text, .warning: .text, .danger: .text, .info: .text, .disabled: .ui, .controlBorder: .ui,
            .borderFocused: .ui, .borderAccent: .ui, .borderDanger: .ui, .inverse: .text, .accentForeground: .text, .dangerForeground: .text
        ], washSteps: [.hover: 2, .pressed: 4, .highlight: 2, .selected: 4, .dangerSurface: 4, .disabledSurface: 1], chartLadder: [.ui, .large, .text, .body], chartCandidateLimit: 64)

    public var requirements: [SchemeRoleKey: ContrastRequirement]
    public var washSteps: [SchemeRoleKey: Double]
    public var chartLadder: [ContrastRequirement]
    public var chartCandidateLimit: Int

    fileprivate func requirement(for role: SchemeRoleKey, contrast: SchemeContrast) -> ContrastRequirement { requirements[role]?.promoted(for: contrast) ?? .init() }

    fileprivate func separation(for wash: SchemeRoleKey, unit: Double) -> Double { max(0, washSteps[wash] ?? 0) * unit }

    fileprivate func chartRequirements(for contrast: SchemeContrast) -> [ContrastRequirement] { Array(chartLadder.map { $0.promoted(for: contrast) }.uniqued()) }
}

public struct ColorScale: Equatable, Hashable, Sendable {
    public let backdrops: [PerceptualColor]
    public let stops: [PerceptualColor]
    public let solutions: [ContrastSolution]
    private let measuredContrast: [[ContrastAlgorithm: Double]]

    public init(backdrops: [PerceptualColor], stops: [PerceptualColor], backing: PerceptualColor? = nil) {
        self.init(backdrops: backdrops, stops: stops, solutions: [], evaluation: ContrastEvaluation(backdrops: backdrops, backing: backing, view: \.self), view: \.self)
    }

    private init(backdrops: [PerceptualColor], stops: [PerceptualColor], solutions: [ContrastSolution], evaluation: ContrastEvaluation, view: (PerceptualColor) -> PerceptualColor) {
        self.backdrops = backdrops
        self.stops = stops
        self.solutions = solutions
        measuredContrast = stops.map { stop in
            Dictionary(uniqueKeysWithValues: ContrastAlgorithm.allCases.compactMap { algorithm in evaluation.minimum(algorithm, for: stop, absolute: true, view: view).map { (algorithm, $0) } })
        }
    }

    public static func solve(
        seed: PerceptualColor, backdrops: [PerceptualColor], targets: [ContrastRequirement], gamut: ColorGamut = .sRGB, shift: Double = 0.0, backing: PerceptualColor? = nil,
        view: (PerceptualColor) -> PerceptualColor = \.self
    ) -> Self {
        let lch = seed.oklch
        let anchor = lch.lightness
        let chroma = lch.chroma
        let hue = lch.hue
        let share: Double =
            hue.map { angle in
                let sourceGamut = seed.gamut ?? gamut
                let cusp = sourceGamut.findCuspOKLCH(hueDegrees: angle).chroma
                return cusp > 0 ? min(max(chroma / cusp, 0.0), 1.0) : 0.0
            } ?? 0.0
        func tone(_ lightness: Double) -> PerceptualColor {
            let toneHue = hue.map { angle in constrainAngle(angle + shift * (lightness - anchor)) }
            let toneChroma = toneHue.map { angle in share == 0 ? 0.0 : share * gamut.maximumChroma(lightness: lightness, hueDegrees: angle) } ?? 0.0
            let chroma = toneChroma <= 4e-6 ? 0 : toneChroma
            return PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: chroma == 0 ? nil : toneHue, alpha: seed.alpha, headroom: seed.headroom)
        }
        let evaluation = ContrastEvaluation(backdrops: backdrops, backing: backing, view: view)
        let poles = [0.0, 1.0].map { endpoint in
            let color = tone(endpoint)
            return (endpoint, targets.map { evaluation.margin(for: color, requirement: $0, view: view) }.min() ?? 0)
        }
        let extreme = poles[0].1 > poles[1].1 ? 0.0 : 1.0
        let landmarks = evaluation.lightnesses.map { min(max($0, 0), 1) }
        let start = landmarks.min { lhs, rhs in abs(extreme - lhs) < abs(extreme - rhs) } ?? 0.5
        let solutions: [ContrastSolution] = targets.map { requirement in
            let preferred = evaluation.solve(from: start, towards: [extreme], landmarks: landmarks, requirement: requirement, view: view, curve: tone)
            return switch preferred {
            case .solved: preferred
            case .closest(_, let margin):
                switch evaluation.solve(from: start, towards: [1 - extreme], landmarks: landmarks, requirement: requirement, view: view, curve: tone) {
                case .solved(let color): .solved(color)
                case .closest(let color, let otherMargin) where otherMargin > margin: .closest(color, margin: otherMargin)
                default: preferred
                }
            }
        }
        let orderedStops = solutions.map(\.color).sorted { lhs, rhs in abs(extreme - lhs.oklch.lightness) > abs(extreme - rhs.oklch.lightness) }
        return Self(backdrops: backdrops, stops: Array(orderedStops.uniqued()), solutions: solutions, evaluation: evaluation, view: view)
    }

    public func color(meeting requirement: ContrastRequirement) -> PerceptualColor? {
        let checks = requirement.checks
        return zip(stops, measuredContrast).first { _, readings in checks.allSatisfy { check in check.minimum.isFinite && (readings[check.algorithm] ?? 0) >= check.minimum } }?.0
    }
}

public struct SchemeSeeds: Codable, Equatable, Hashable, Sendable {
    public var light: PerceptualColor
    public var dark: PerceptualColor
    public var accent: PerceptualColor
    public var success: PerceptualColor
    public var warning: PerceptualColor
    public var danger: PerceptualColor
    public var info: PerceptualColor

    public init(
        light: PerceptualColor = PerceptualColor(oklchLightness: 0.96, chroma: 0.008, hue: 260.0), dark: PerceptualColor = PerceptualColor(oklchLightness: 0.15, chroma: 0.008, hue: 260.0),
        accent: PerceptualColor = PerceptualColor(oklchLightness: 0.60, chroma: 0.18, hue: 32.0), success: PerceptualColor = PerceptualColor(oklchLightness: 0.60, chroma: 0.16, hue: 148.0),
        warning: PerceptualColor = PerceptualColor(oklchLightness: 0.70, chroma: 0.16, hue: 80.0), danger: PerceptualColor = PerceptualColor(oklchLightness: 0.58, chroma: 0.20, hue: 25.0),
        info: PerceptualColor = PerceptualColor(oklchLightness: 0.60, chroma: 0.16, hue: 245.0)
    ) {
        self.light = light
        self.dark = dark
        self.accent = accent
        self.success = success
        self.warning = warning
        self.danger = danger
        self.info = info
    }
}

public struct SolvedSchemeRoles: Codable, Equatable, Hashable, Sendable {
    public let values: [SchemeRoleKey: PerceptualColor]
    public let chart: OrderedDictionary<Int, PerceptualColor>
    public let sequential: [PerceptualColor]
    public let diverging: [PerceptualColor]

    private enum CodingKeys: String, CodingKey { case values, chart, chartIndices, sequential, diverging }

    fileprivate init(values: [SchemeRoleKey: PerceptualColor], categorical: OrderedDictionary<Int, PerceptualColor>, sequential: [PerceptualColor], diverging: [PerceptualColor]) {
        self.values = values
        self.chart = categorical
        self.sequential = sequential
        self.diverging = diverging
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let chart = try fields.decode([PerceptualColor].self, forKey: .chart)
            let indices = try fields.decodeIfPresent([Int].self, forKey: .chartIndices) ?? Array(chart.indices)
            return switch indices.count {
            case chart.count where Set(indices).count == chart.count && indices.allSatisfy({ (0..<Int.max).contains($0) }):
                try Self(
                    values: fields.decode([SchemeRoleKey: PerceptualColor].self, forKey: .values), categorical: OrderedDictionary(uniqueKeysWithValues: zip(indices, chart)),
                    sequential: fields.decode([PerceptualColor].self, forKey: .sequential), diverging: fields.decode([PerceptualColor].self, forKey: .diverging))
            default: throw DecodingError.dataCorruptedError(forKey: .chartIndices, in: fields, debugDescription: "Chart colors require distinct nonnegative indices.")
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(values, forKey: .values)
            try fields.encode(Array(chart.values), forKey: .chart)
            try fields.encode(Array(chart.keys), forKey: .chartIndices)
            try fields.encode(sequential, forKey: .sequential)
            try fields.encode(diverging, forKey: .diverging)
        }
    }

    public subscript(key: SchemeRoleKey) -> PerceptualColor { values[key] ?? .clear }

    fileprivate var series: [(SchemeColorKey, PerceptualColor)] {
        chart.map { index, color in (.categorical(index), color) } + sequential.enumerated().map { index, color in (.sequential(index), color) }
            + diverging.enumerated().map { index, color in (.diverging(index), color) }
    }
}

public enum SchemeColorKey: Hashable, Sendable {
    case role(SchemeRoleKey)
    case categorical(Int)
    case sequential(Int)
    case diverging(Int)

    fileprivate var description: String {
        switch self {
        case .role(let key): key.rawValue
        case .categorical(let index): "categorical \(index)"
        case .sequential(let index): "sequential \(index)"
        case .diverging(let index): "diverging \(index)"
        }
    }
}

public enum VerificationFinding: Equatable, Hashable, Sendable {
    case contrast(mode: SchemeMode, target: SchemeColorKey, backdrop: [SchemeRoleKey], algorithm: ContrastAlgorithm, measured: Double, minimum: Double)
    case distinction(mode: SchemeMode, role: SchemeRoleKey, backdrop: SchemeRoleKey, distance: Double, minimum: Double)
    case gamut(mode: SchemeMode, target: SchemeColorKey, gamut: ColorGamut, excursion: Double)

    fileprivate var mode: SchemeMode {
        switch self {
        case .contrast(let mode, _, _, _, _, _), .distinction(let mode, _, _, _, _), .gamut(let mode, _, _, _): mode
        }
    }

    fileprivate var ratio: Double {
        switch self {
        case .contrast(_, _, _, _, let measured, let minimum): measured / max(minimum, 1e-12)
        case .distinction(_, _, _, let distance, let minimum): distance / max(minimum, 1e-12)
        case .gamut(_, _, _, let excursion): 1 / (1 + excursion)
        }
    }
}

extension VerificationFinding: ErrorFactFormattable {
    public func formattedFact() -> String? {
        switch self {
        case .contrast(let mode, let target, let backdrop, let algorithm, let measured, let minimum):
            ([mode.rawValue, target.description, "on"] + backdrop.map(\.rawValue) + [algorithm.rawValue, "\(measured)", "below", "\(minimum)"]).joined(separator: " ")
        case .distinction(let mode, let role, let backdrop, let distance, let minimum):
            [mode.rawValue, role.rawValue, "from", backdrop.rawValue, "\(distance)", "below", "\(minimum)"].joined(separator: " ")
        case .gamut(let mode, let target, let gamut, let excursion): [mode.rawValue, target.description, "outside", gamut.rawValue, "by", "\(excursion)"].joined(separator: " ")
        }
    }
}

public struct SolvedColorScheme: Equatable, Hashable, Sendable {
    // --- [DEFAULT]

    public static let `default`: Self = {
        switch Result(catching: { () throws(ColorError) in try solve() }) {
        case .success(let scheme): scheme
        case .failure(let error): preconditionFailure("Default color scheme failed verification: \(error)")
        }
    }()

    // --- [PROPERTIES]

    public let seeds: SchemeSeeds
    public let variant: SchemeVariant
    public let contrast: SchemeContrast
    public let policy: SchemePolicy
    public let distinction: Double
    public let gamut: ColorGamut
    public let lightViewing: ViewingConditions
    public let darkViewing: ViewingConditions
    public let light: SolvedSchemeRoles
    public let dark: SolvedSchemeRoles

    // --- [DERIVATION]

    public static func derive(
        seeds: SchemeSeeds = SchemeSeeds(), variant: SchemeVariant = .fidelity, contrast: SchemeContrast = .standard, distinction: Double = PerceptualColor.jnd, gamut: ColorGamut = .sRGB,
        viewing: (light: ViewingConditions, dark: ViewingConditions)? = nil, policy: SchemePolicy = .standard
    ) throws(ColorError) -> Self {
        try candidate(seeds: seeds, variant: variant, contrast: contrast, distinction: max(distinction, PerceptualColor.jnd), gamut: gamut, viewing: viewing, policy: policy).validated()
    }

    private static func candidate(
        seeds: SchemeSeeds, variant: SchemeVariant, contrast: SchemeContrast, distinction: Double, gamut: ColorGamut, viewing: (light: ViewingConditions, dark: ViewingConditions)?,
        policy: SchemePolicy
    ) -> Self {
        let resolved = resolveSeeds(seeds, variant: variant, gamut: gamut, viewing: viewing)
        let lightSolved = deriveRoles(
            canvas: resolved.tuned.light, pole: resolved.tuned.dark, hues: resolved.tuned, variant: variant, contrast: contrast, gamut: gamut, distinction: distinction, viewing: resolved.lightViewing,
            reference: resolved.lightViewing, policy: policy)
        let darkSolved = deriveRoles(
            canvas: resolved.tuned.dark, pole: resolved.tuned.light, hues: resolved.tuned, variant: variant, contrast: contrast, gamut: gamut, distinction: distinction, viewing: resolved.darkViewing,
            reference: resolved.lightViewing, policy: policy)
        let bands = policy.chartRequirements(for: contrast).count
        let separationMinimum = 2 * distinction
        func isDistinct(_ sample: PerceptualColor, among accepted: [PerceptualColor]) -> Bool {
            !accepted.contains { color in color.deltaE(to: sample) < separationMinimum || ColorDeficiency.isConfusable(color, sample, minimumDistance: separationMinimum) }
        }
        let initial = (accepted: [(index: Int, light: PerceptualColor, dark: PerceptualColor)](), misses: 0, index: 0)
        let chart = sequence(first: initial) { state in
            switch (state.index < policy.chartCandidateLimit, state.misses < bands) {
            case (true, true):
                let index = state.index
                let light = lightSolved.candidate(index)
                let dark = darkSolved.candidate(index)
                switch (light, dark) {
                case (.solved(let light), .solved(let dark)) where isDistinct(light, among: state.accepted.map(\.light)) && isDistinct(dark, among: state.accepted.map(\.dark)):
                    return (state.accepted + [(index, light, dark)], 0, index + 1)
                default: return (state.accepted, state.misses + 1, index + 1)
                }
            default: return nil
            }
        }.reduce(initial) { _, next in next }.accepted
        let lightRoles = SolvedSchemeRoles(
            values: lightSolved.values, categorical: OrderedDictionary(uniqueKeysWithValues: chart.map { ($0.index, $0.light) }), sequential: lightSolved.sequential, diverging: lightSolved.diverging)
        let darkRoles = SolvedSchemeRoles(
            values: darkSolved.values, categorical: OrderedDictionary(uniqueKeysWithValues: chart.map { ($0.index, $0.dark) }), sequential: darkSolved.sequential, diverging: darkSolved.diverging)
        return Self(
            seeds: seeds, variant: variant, contrast: contrast, policy: policy, distinction: distinction, gamut: gamut, lightViewing: resolved.lightViewing, darkViewing: resolved.darkViewing,
            light: lightRoles, dark: darkRoles)
    }

    public static func solve(
        mode: SchemeMode? = nil, seeds: SchemeSeeds = SchemeSeeds(), variant: SchemeVariant = .fidelity, contrast: SchemeContrast = .standard, distinction: Double = PerceptualColor.jnd,
        gamut: ColorGamut = .sRGB, viewing: (light: ViewingConditions, dark: ViewingConditions)? = nil, policy: SchemePolicy = .standard
    ) throws(ColorError) -> Self {
        let requiredDistinction = max(distinction, PerceptualColor.jnd)
        func scheme(_ seeds: SchemeSeeds) -> Self { candidate(seeds: seeds, variant: variant, contrast: contrast, distinction: requiredDistinction, gamut: gamut, viewing: viewing, policy: policy) }
        let initial = scheme(seeds)
        let findings = initial.verify()
        return findings.isEmpty ? initial : try initial.correcting(canvasesIn: mode, findings: findings, viewing: viewing)
    }

    private func correcting(canvasesIn mode: SchemeMode?, findings: [VerificationFinding], viewing: (light: ViewingConditions, dark: ViewingConditions)?) throws(ColorError) -> Self {
        func scheme(_ seeds: SchemeSeeds) -> Self { Self.candidate(seeds: seeds, variant: variant, contrast: contrast, distinction: distinction, gamut: gamut, viewing: viewing, policy: policy) }
        let failedModes = Set(findings.map(\.mode))
        let modes = mode.map { [$0] } ?? SchemeMode.allCases.sorted { lhs, rhs in !failedModes.contains(lhs) && failedModes.contains(rhs) }
        let endpoint = modes.reduce(into: seeds) { candidate, mode in candidate[keyPath: mode.seedPath] = seeds[keyPath: mode.seedPath].withOKLCH(lightness: { _ in mode.roomTarget }, in: gamut) }
        let feasible = try scheme(endpoint).validated()
        let adjusted = modes.reduce(feasible.seeds) { held, mode in
            let path = mode.seedPath
            let start = seeds[keyPath: path]
            let end = held[keyPath: path]
            func replacing(_ color: PerceptualColor) -> SchemeSeeds {
                var next = held
                next[keyPath: path] = color
                return next
            }
            let startL = start.oklch.lightness
            let endL = end.oklch.lightness
            func atLightness(_ lightness: Double) -> PerceptualColor {
                switch lightness {
                case startL: start
                case endL: end
                default: start.withOKLCH(lightness: { _ in lightness }, in: gamut)
                }
            }
            func accepts(_ color: PerceptualColor) -> Bool { !scheme(replacing(color)).verificationFindings().contains { _ in true } }
            return accepts(start)
                ? replacing(start)
                : {
                    let hosted = PerceptualColor.solve(
                        curve: atLightness,
                        accepts: { color in
                            let resolved = resolveSeeds(replacing(color), variant: variant, gamut: gamut, viewing: viewing)
                            let contexts = [
                                (canvas: resolved.tuned.light, pole: resolved.tuned.dark, viewing: resolved.lightViewing),
                                (canvas: resolved.tuned.dark, pole: resolved.tuned.light, viewing: resolved.darkViewing)
                            ]
                            return contexts.allSatisfy { context in
                                arrangeGrounds(
                                    canvas: context.canvas, pole: context.pole, hues: resolved.tuned, variant: variant, contrast: contrast, gamut: gamut, distinction: distinction,
                                    viewing: context.viewing, policy: policy
                                ).satisfiesConstraints
                            }
                        }, from: startL, to: endL)
                    let nearest = PerceptualColor.solve(curve: atLightness, accepts: accepts, from: hosted?.oklch.lightness ?? startL, to: endL)
                    return replacing(nearest ?? end)
                }()
        }
        return try scheme(adjusted).validated()
    }

    private func validated() throws(ColorError) -> Self {
        switch verificationFindings().min(by: { lhs, rhs in lhs.ratio < rhs.ratio }) {
        case let worst?: throw ColorError(.unverified(worst))
        case nil: self
        }
    }

    public static func mode(for canvas: PerceptualColor) -> SchemeMode {
        let whiteMargin = PerceptualColor.white.margin(against: [canvas], requirement: .text)
        let blackMargin = PerceptualColor.black.margin(against: [canvas], requirement: .text)
        return whiteMargin > blackMargin ? .dark : .light
    }

    // --- [QUERIES]

    public func roles(for mode: SchemeMode) -> SolvedSchemeRoles {
        switch mode {
        case .light: light
        case .dark: dark
        }
    }

    public func token(_ key: SchemeRoleKey) -> (light: PerceptualColor, dark: PerceptualColor, isAdaptive: Bool) {
        let lightColor = light[key]
        let darkColor = dark[key]
        return (lightColor, darkColor, lightColor != darkColor)
    }

    public func requirement(for key: SchemeRoleKey) -> ContrastRequirement? { policy.requirements[key]?.promoted(for: contrast) }

    public func separation(role: SchemeRoleKey, ground: SchemeRoleKey) -> Double? {
        washSpecs.first { item in item.key == role }.map { spec in policy.separation(for: spec.key, unit: distinction) } ?? (role != ground && groundOrder.contains(role) ? distinction : nil)
    }

    public func verify() -> [VerificationFinding] { Array(verificationFindings()) }

    private func verificationFindings() -> some Sequence<VerificationFinding> {
        let contexts: [(mode: SchemeMode, roles: SolvedSchemeRoles, backdrops: [(layers: [SchemeRoleKey], color: PerceptualColor)], sight: SightModel)] = [
            (.light, light, buildBackdrops(from: light.values), lightViewing.sight), (.dark, dark, buildBackdrops(from: dark.values), darkViewing.sight)
        ]
        let contrastSpecs = SchemeRoleKey.allCases.compactMap { role in requirement(for: role).map { (role: role, requirement: $0, group: fillGroups.first { $0.label == role }) } }
        func checkContrast(
            mode: SchemeMode, sight: SightModel, target: SchemeColorKey, color: PerceptualColor, requirement: ContrastRequirement, behind: [(layers: [SchemeRoleKey], color: PerceptualColor)]
        ) -> some Sequence<VerificationFinding> {
            product(behind, requirement.checks).lazy.compactMap { backdrop, check -> VerificationFinding? in
                let measured = color.contrast(against: backdrop.color, algorithm: check.algorithm, view: sight.view).map(abs) ?? 0
                return isShort(measured, minimum: check.minimum)
                    ? .contrast(mode: mode, target: target, backdrop: backdrop.layers, algorithm: check.algorithm, measured: measured, minimum: check.minimum) : nil
            }
        }
        let contrastFindings = product(contexts, contrastSpecs).lazy.flatMap { context, spec in
            let behind = spec.group.map { group in [group.rest, group.hover, group.pressed].map { fill in ([fill], context.roles[fill]) } } ?? context.backdrops
            return checkContrast(mode: context.mode, sight: context.sight, target: .role(spec.role), color: context.roles[spec.role], requirement: spec.requirement, behind: behind)
        }
        let chartFloor = policy.chartRequirements(for: contrast).first ?? .init()
        let seriesFindings = contexts.lazy.flatMap { context in
            context.roles.series.lazy.flatMap { key, color in checkContrast(mode: context.mode, sight: context.sight, target: key, color: color, requirement: chartFloor, behind: context.backdrops) }
        }
        let gamutFindings = contexts.lazy.flatMap { context in
            let tokens = SchemeRoleKey.allCases.map { role in (SchemeColorKey.role(role), context.roles[role]) }
            return (tokens + context.roles.series).lazy.compactMap { target, color -> VerificationFinding? in
                let channels = color.linear(gamut)
                let excursion = max(0, -simd_reduce_min(channels), simd_reduce_max(channels) - 1)
                return excursion > 1e-6 ? .gamut(mode: context.mode, target: target, gamut: gamut, excursion: excursion) : nil
            }
        }
        let separationRoles = groundOrder + washSpecs.map(\.key)
        let distinctionFindings = product(contexts, product(separationRoles, groundOrder)).lazy.compactMap { context, pair -> VerificationFinding? in
            let (role, base) = pair
            return separation(role: role, ground: base).flatMap { minimum in
                let composited = context.roles[role].composited(over: context.roles[base])
                let distance = context.sight.distance(from: context.roles[base], to: composited, method: .ok)
                return isIndistinct(distance, minimum: minimum) ? VerificationFinding.distinction(mode: context.mode, role: role, backdrop: base, distance: distance, minimum: minimum) : nil
            }
        }
        return chain(chain(contrastFindings, seriesFindings), chain(gamutFindings, distinctionFindings))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func isShort(_ measured: Double, minimum: Double) -> Bool { !measured.isFinite || !minimum.isFinite || measured < minimum }

private func isIndistinct(_ distance: Double, minimum: Double) -> Bool { !distance.isFinite || distance + 1e-9 < minimum }

private func resolveSeeds(
    _ seeds: SchemeSeeds, variant: SchemeVariant, gamut: ColorGamut, viewing: (light: ViewingConditions, dark: ViewingConditions)?
) -> (tuned: SchemeSeeds, lightViewing: ViewingConditions, darkViewing: ViewingConditions) {
    func fit(_ color: PerceptualColor) -> PerceptualColor { color.gamutMapped(to: gamut) }
    func tuneMode(_ color: PerceptualColor) -> PerceptualColor {
        switch variant {
        case .fidelity: fit(color)
        case .tonal: color.withOKLCH(hue: { existing in seeds.accent.oklch.hue ?? existing }, in: gamut)
        case .vibrant: fit(color)
        case .monochrome: fit(color.withOKLCH(chroma: { _ in 0.0 }, in: gamut))
        }
    }
    func tuneHue(_ color: PerceptualColor) -> PerceptualColor {
        switch variant {
        case .fidelity, .tonal: fit(color)
        case .vibrant:
            color.oklch.hue.map { hue in
                let lightness = color.oklch.lightness
                let maxChroma = gamut.maximumChroma(lightness: lightness, hueDegrees: hue)
                return fit(PerceptualColor(oklchLightness: lightness, chroma: maxChroma, hue: hue, alpha: color.alpha))
            } ?? fit(color)
        case .monochrome: fit(color.withOKLCH(chroma: { _ in 0.0 }, in: gamut))
        }
    }
    let tuned = SchemeSeeds(
        light: tuneMode(seeds.light), dark: tuneMode(seeds.dark), accent: tuneHue(seeds.accent), success: tuneHue(seeds.success), warning: tuneHue(seeds.warning), danger: tuneHue(seeds.danger),
        info: tuneHue(seeds.info))
    let reference = ViewingConditions.srgb
    let luminance = reference.adapting / max(reference.background, 1e-12)
    func conditions(for canvas: PerceptualColor) -> ViewingConditions {
        ViewingConditions(white: reference.white, luminance: luminance, surround: reference.surround * luminance, glare: reference.glare, background: SightModel.reference.seen(canvas))
    }
    let lightViewing = viewing?.light ?? conditions(for: tuned.light)
    let darkViewing = viewing?.dark ?? conditions(for: tuned.dark)
    return (tuned, lightViewing, darkViewing)
}

private func arrangeGrounds(
    canvas: PerceptualColor, pole: PerceptualColor, hues: SchemeSeeds, variant: SchemeVariant, contrast: SchemeContrast, gamut: ColorGamut, distinction: Double, viewing: ViewingConditions,
    policy: SchemePolicy
) -> (grounds: [SchemeRoleKey: PerceptualColor], satisfiesConstraints: Bool) {
    let sight = viewing.sight
    let isDarkerPreference = canvas.luminance > pole.luminance
    let extreme = isDarkerPreference ? PerceptualColor(gamut: gamut, linear: .zero) : PerceptualColor(gamut: gamut, linear: .one)
    let opposite = isDarkerPreference ? PerceptualColor(gamut: gamut, linear: .one) : PerceptualColor(gamut: gamut, linear: .zero)
    let white = PerceptualColor(gamut: gamut, linear: .one)
    let fillLabels = Set(fillGroups.map(\.label))
    let requirements = policy.requirements.filter { !fillLabels.contains($0.key) }.values.map { $0.promoted(for: contrast) } + policy.chartRequirements(for: contrast)
    let strictest = ContrastRequirement(wcag21: requirements.compactMap(\.wcag21).max(), apca: requirements.compactMap(\.apca).max())
    func keeps(_ ground: PerceptualColor) -> Bool {
        let washBackdrops = washSpecs.map { spec in
            sight.wash(spec.ink.color(pole: pole, hues: hues), minimumDistance: policy.separation(for: spec.key, unit: distinction), over: [ground]).composited(over: ground)
        }
        return extreme.meetsMinimum(against: [ground] + washBackdrops, requirement: strictest, view: sight.view)
    }
    func satisfiesConstraints(_ grounds: [SchemeRoleKey: PerceptualColor]) -> Bool {
        let ordered = groundOrder.compactMap { key in grounds[key] }
        return ordered.enumerated().allSatisfy { index, ground in
            keeps(ground) && ordered.prefix(index).allSatisfy { prior in !isIndistinct(sight.distance(from: prior, to: ground), minimum: distinction) }
        }
    }
    func ray(from start: PerceptualColor, to end: PerceptualColor) -> (Double) -> PerceptualColor {
        { step in variant.toward(start, end, step: step * distinction, sight: sight).gamutMapped(to: gamut) }
    }
    let planeCount = planeOrder.count
    let planeLayouts = (0..<planeCount).lazy.map { index in
        let poleward = planeCount - 1 - index
        let planes = Dictionary(
            uniqueKeysWithValues: planeOrder.enumerated().map { step, key -> (SchemeRoleKey, PerceptualColor) in
                let color = step <= poleward ? ray(from: canvas, to: pole)(Double(step)) : ray(from: canvas, to: opposite)(Double(step - poleward))
                return (key, color)
            })
        let lightest = planeOrder.compactMap { key in planes[key] }.max { lhs, rhs in lhs.luminance < rhs.luminance } ?? canvas
        let raised = Dictionary(uniqueKeysWithValues: raisedOrder.enumerated().map { idx, key in (key, ray(from: lightest, to: white)(Double(idx + 1))) })
        return planes.merging(raised) { _, rhs in rhs }
    }
    return planeLayouts.first(where: satisfiesConstraints).map { ($0, true) }
        ?? {
            let anchorLab = sight.seen(canvas).oklab
            let poleOffset = sight.seen(pole).oklab - anchorLab
            let tintHue = variant == .monochrome ? nil : PerceptualColor(oklab: SIMD3(0.0, poleOffset.y, poleOffset.z)).oklch.hue
            func apexRays(for end: PerceptualColor) -> [(Double) -> PerceptualColor] {
                let span = sight.seen(end).oklab - anchorLab
                let spanLengthSquared = simd_length_squared(span)
                switch (spanLengthSquared, tintHue) {
                case (let length, let angle?) where length > 0:
                    let direction = PerceptualColor(oklchLightness: 0, chroma: 1, hue: angle).oklab
                    let across = direction - span * (simd_dot(direction, span) / length)
                    let acrossLengthSquared = simd_length_squared(across)
                    let midpoint = anchorLab + span * 0.5
                    return acrossLengthSquared > 0
                        ? [1.0, -1.0].map { sign in
                            let height = sign * sqrt(0.75 * length / acrossLengthSquared)
                            let apex = sight.unseen(PerceptualColor(oklab: midpoint + across * height))
                            return ray(from: canvas, to: apex)
                        } : []
                default: return []
                }
            }
            let rays = [ray(from: canvas, to: pole), ray(from: canvas, to: opposite)] + apexRays(for: pole) + apexRays(for: opposite)
            let origin = ray(from: canvas, to: pole)(0.0)
            let scattered = groundOrder.dropFirst().reduce((grounds: [SchemeRoleKey.canvas: origin], placed: [(index: Int, color: PerceptualColor)]())) { state, key in
                let candidates = rays.enumerated().map { index, next -> (index: Int, color: PerceptualColor) in
                    let count = state.placed.count { item in item.index == index }
                    return (index, next(Double(count + 1)))
                }
                let placed = [origin] + state.placed.map(\.color)
                let chosen =
                    candidates.first { candidate in keeps(candidate.color) && placed.allSatisfy { other in !isIndistinct(sight.distance(from: other, to: candidate.color), minimum: distinction) } }
                    ?? candidates[0]
                return (state.grounds.merging([key: chosen.color]) { _, rhs in rhs }, state.placed + [chosen])
            }
            return (scattered.grounds, satisfiesConstraints(scattered.grounds))
        }()
}

private func deriveRoles(
    canvas: PerceptualColor, pole: PerceptualColor, hues: SchemeSeeds, variant: SchemeVariant, contrast: SchemeContrast, gamut: ColorGamut, distinction: Double, viewing: ViewingConditions,
    reference: ViewingConditions, policy: SchemePolicy
) -> (values: [SchemeRoleKey: PerceptualColor], sequential: [PerceptualColor], diverging: [PerceptualColor], candidate: (Int) -> ContrastSolution) {
    let ladder = policy.chartRequirements(for: contrast)
    let sight = viewing.sight
    let prefer: LightnessPreference = canvas.luminance > pole.luminance ? .darker : .lighter
    let white = PerceptualColor(gamut: gamut, linear: .one)
    let black = PerceptualColor(gamut: gamut, linear: .zero)
    let grounds = arrangeGrounds(canvas: canvas, pole: pole, hues: hues, variant: variant, contrast: contrast, gamut: gamut, distinction: distinction, viewing: viewing, policy: policy).grounds
    let groundColors = groundOrder.compactMap { key in grounds[key] }
    let washes = Dictionary(
        uniqueKeysWithValues: washSpecs.map { spec in
            (spec.key, sight.wash(spec.ink.color(pole: pole, hues: hues), minimumDistance: policy.separation(for: spec.key, unit: distinction), over: groundColors))
        })
    let groundAndWashLayers = grounds.merging(washes) { _, rhs in rhs }
    let behind = buildBackdrops(from: groundAndWashLayers).map(\.color)
    func fit(_ color: PerceptualColor) -> PerceptualColor { color.gamutMapped(to: gamut) }
    func requirement(_ role: SchemeRoleKey) -> ContrastRequirement { policy.requirement(for: role, contrast: contrast) }
    func solve(_ role: SchemeRoleKey, from start: PerceptualColor) -> PerceptualColor {
        start.withContrast(against: behind, requirement: requirement(role), gamut: gamut, prefer: prefer, view: sight.view).color
    }
    let appearance =
        variant == .monochrome ? nil : (evaluation: ContrastEvaluation(backdrops: behind, backing: nil, view: sight.view), extremeJ: viewing.correlates(of: prefer == .darker ? black : white).j)
    func ink(_ role: SchemeRoleKey, from seed: PerceptualColor) -> PerceptualColor {
        switch appearance {
        case nil: return solve(role, from: seed.withAlpha(1))
        case (let evaluation, let extremeJ)?:
            let target = reference.correlates(of: seed)
            func curve(_ lightness: Double) -> PerceptualColor {
                let fitted = PerceptualColor.solve(
                    curve: { colorfulness in viewing.color(from: CAMInput(j: lightness, m: colorfulness, h: target.h)) }, accepts: { color in color.inGamut(gamut) }, from: target.m, to: 0)
                return fit(fitted ?? viewing.color(from: CAMInput(j: lightness, m: 0, h: target.h)))
            }
            let level = requirement(role)
            return PerceptualColor.solve(curve: curve, accepts: { evaluation.margin(for: $0, requirement: level, view: sight.view) >= 1 }, from: target.j, to: extremeJ)
                ?? evaluation.solve(from: target.j, towards: [extremeJ], landmarks: [], requirement: level, view: sight.view, curve: curve).color
        }
    }
    func fill(_ role: SchemeRoleKey, rest: PerceptualColor) -> (hover: PerceptualColor, pressed: PerceptualColor, label: PerceptualColor) {
        let level = requirement(role)
        let candidates: [PerceptualColor] = [canvas, pole]
        let label = candidates.max { lhs, rhs in lhs.margin(against: [rest], requirement: level, view: sight.view) < rhs.margin(against: [rest], requirement: level, view: sight.view) } ?? pole
        let pressedStep = policy.separation(for: .pressed, unit: distinction)
        let probe = variant.toward(rest, label, step: pressedStep, sight: sight)
        let target = label.meetsMinimum(against: [probe], requirement: level, view: sight.view) ? label : rest.withOKLCH(lightness: { _ in label.luminance > rest.luminance ? 0 : 1 }, in: gamut)
        let hover = fit(variant.toward(rest, target, step: policy.separation(for: .hover, unit: distinction), sight: sight))
        let pressed = fit(variant.toward(rest, target, step: pressedStep, sight: sight))
        let resolvedLabel = label.withContrast(against: [rest, hover, pressed], requirement: level, gamut: gamut, view: sight.view).color
        return (hover, pressed, resolvedLabel)
    }
    let threshold = solve(.controlBorder, from: canvas)
    let muted = solve(.muted, from: canvas)
    let foreground = solve(.foreground, from: pole)
    let accent = ink(.accent, from: hues.accent)
    let danger = ink(.danger, from: hues.danger)
    let edge = ink(.borderAccent, from: hues.accent)
    let strong = fill(.inverse, rest: foreground)
    let primary = fill(.accentForeground, rest: accent)
    let destructive = fill(.dangerForeground, rest: danger)
    let farthestGround = groundOrder.compactMap { key in groundAndWashLayers[key] }.max { lhs, rhs in sight.distance(from: canvas, to: lhs) < sight.distance(from: canvas, to: rhs) } ?? canvas
    let borderSubtle = fit(farthestGround.mixed(with: threshold, ratio: 1.0 / 3.0))
    let border = fit(farthestGround.mixed(with: threshold, ratio: 2.0 / 3.0))
    let targetScrimDistance = sight.distance(from: canvas, to: threshold)
    let scrim =
        PerceptualColor.solve(
            curve: { alpha in black.withAlpha(alpha) }, accepts: { veil in sight.distance(from: veil.composited(over: canvas), to: veil.composited(over: foreground)) <= targetScrimDistance },
            from: 0.0, to: 1.0) ?? black
    let shadow = sight.wash(black, minimumDistance: 4.0 * distinction, over: groundColors)
    let values: [SchemeRoleKey: PerceptualColor] = groundAndWashLayers.merging([
        .foreground: foreground, .secondary: solve(.secondary, from: foreground.mixed(with: muted)), .muted: muted, .accent: accent, .success: ink(.success, from: hues.success),
        .warning: ink(.warning, from: hues.warning), .danger: danger, .info: ink(.info, from: hues.info),
        .disabled: requirement(.disabled) == requirement(.controlBorder) ? threshold : solve(.disabled, from: canvas), .controlBorder: threshold,
        .borderFocused: requirement(.borderFocused) == requirement(.borderAccent) ? edge : ink(.borderFocused, from: hues.accent), .borderAccent: edge,
        .borderDanger: ink(.borderDanger, from: hues.danger), .inverse: strong.label, .foregroundHover: strong.hover, .foregroundPressed: strong.pressed, .accentForeground: primary.label,
        .accentHover: primary.hover, .accentPressed: primary.pressed, .dangerForeground: destructive.label, .dangerHover: destructive.hover, .dangerPressed: destructive.pressed,
        .borderSubtle: borderSubtle, .border: border, .scrim: scrim, .shadow: shadow
    ]) { _, rhs in rhs }
    func turn(_ degrees: Double) -> PerceptualColor { hues.accent.withOKLCH(hue: { existing in existing.map { $0 + degrees } }, in: gamut) }
    let floor = ladder.first ?? .init()
    func retainContrast(_ color: PerceptualColor) -> PerceptualColor { color.withContrast(against: behind, requirement: floor, gamut: gamut, prefer: prefer, view: sight.view).color }
    func arm(_ seed: PerceptualColor) -> [PerceptualColor] {
        let targets = [ladder.first, ladder.last].compactMap(\.self).uniqued()
        let solvedStops = ColorScale.solve(seed: seed, backdrops: behind, targets: Array(targets), gamut: gamut, view: sight.view).stops
        return solvedStops.isEmpty ? [] : sampleArcLength(stops: solvedStops, count: max(policy.chartLadder.count, 1), gamut: gamut).map(retainContrast)
    }
    let sequential = arm(hues.accent)
    let opposing = arm(turn(180))
    let diverging = ladder.isEmpty ? [] : Array(opposing.reversed()) + [retainContrast(threshold)] + sequential
    let candidate: (Int) -> ContrastSolution = { index in
        let golden = Double(index) * 180 * (3 - sqrt(5.0))
        let target = ladder[index % ladder.count]
        return ColorScale.solve(seed: turn(golden), backdrops: behind, targets: [target], gamut: gamut, view: sight.view).solutions[0]
    }
    return (values, sequential, diverging, candidate)
}

private func buildBackdrops(from roles: [SchemeRoleKey: PerceptualColor]) -> [(layers: [SchemeRoleKey], color: PerceptualColor)] {
    groundOrder.flatMap { ground -> [(layers: [SchemeRoleKey], color: PerceptualColor)] in
        let base = roles[ground] ?? .clear
        let washLayers = washSpecs.map { spec -> (layers: [SchemeRoleKey], color: PerceptualColor) in
            let washColor = roles[spec.key] ?? .clear
            return ([spec.key, ground], washColor.composited(over: base))
        }
        return [([ground], base)] + washLayers
    }
}

private func sampleArcLength(stops: [PerceptualColor], count: Int, gamut: ColorGamut) -> [PerceptualColor] {
    switch (stops.count, count) {
    case (...1, _), (_, ...0): return Array(repeating: stops.first ?? .black, count: max(count, 1))
    default: ()
    }
    let sampleT: (Double) -> PerceptualColor = { t in
        let clamped = min(max(t, 0.0), 1.0)
        let segmentCount = Double(stops.count - 1)
        let scaled = clamped * segmentCount
        let index = min(Int(floor(scaled)), stops.count - 2)
        let localT = scaled - Double(index)
        return stops[index].mixed(with: stops[index + 1], ratio: localT, in: .oklab)
    }
    let backdrops: [PerceptualColor] = [PerceptualColor(gamut: gamut, linear: .zero), PerceptualColor(gamut: gamut, linear: .one)]
    func measure(_ points: [(t: Double, color: PerceptualColor)]) -> [(t: Double, color: PerceptualColor, sum: Double)] {
        let distances = points.adjacentPairs().map { pair -> Double in
            backdrops.map { backdrop in pair.0.color.composited(over: backdrop).deltaE(to: pair.1.color.composited(over: backdrop), method: .ok) }.max() ?? 0.0
        }
        let cumulative = distances.reductions(0.0, +)
        return zip(points, cumulative).map { point, sum in (point.t, point.color, sum) }
    }
    func refine(_ knots: [(t: Double, color: PerceptualColor, sum: Double)], depth: Int) -> [(t: Double, color: PerceptualColor, sum: Double)] {
        let pairs = knots.adjacentPairs().flatMap { pair -> [(t: Double, color: PerceptualColor)] in
            let midT = (pair.0.t + pair.1.t) / 2.0
            return [(midT, sampleT(midT)), (pair.1.t, pair.1.color)]
        }
        let first = knots.first.map { point in [(point.t, point.color)] } ?? []
        let finer = measure(first + pairs)
        let delta = abs((finer.last?.sum ?? 0.0) - (knots.last?.sum ?? 0.0))
        return (delta < 1e-6 || depth >= 6) ? finer : refine(finer, depth: depth + 1)
    }
    let pieces = max(stops.count - 1, 1)
    let initial = (0...pieces).map { idx -> (t: Double, color: PerceptualColor) in
        let t = Double(idx) / Double(pieces)
        return (t, sampleT(t))
    }
    let knots = refine(measure(initial), depth: 0)
    let totalLength = knots.last?.sum ?? 0.0
    return (0..<count).map { idx in
        let fraction = count > 1 ? Double(idx) / Double(count - 1) : 0.5
        let target = totalLength * fraction
        let above = min(max(knots.prefix { knot in knot.sum < target }.count, 1), knots.count - 1)
        let from = knots[above - 1]
        let into = knots[above]
        let span = into.sum - from.sum
        let localRatio = span > 0 ? (target - from.sum) / span : 0.0
        let sample = sampleT(from.t + (into.t - from.t) * localRatio)
        return sample.gamutMapped(to: gamut)
    }
}
