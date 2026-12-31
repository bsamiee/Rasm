internal import Algorithms
public import Color
internal import ColorUI
private import Containers
public import CoreFoundation
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ResolvedAppearance: Hashable, Sendable {
    public var colorScheme: ColorScheme = .dark
    public var contrast: ColorSchemeContrast = .standard
    public var displayScale: CGFloat = 2
    public var dynamicRange: SwiftUI.Image.DynamicRange? = nil
    public var reduceTransparency: Bool = false
    public var differentiateWithoutColor: Bool = false

    public init(environment: EnvironmentValues) {
        self.init(
            colorScheme: environment.colorScheme, contrast: environment.colorSchemeContrast, displayScale: environment.displayScale, dynamicRange: environment.allowedDynamicRange,
            reduceTransparency: environment.accessibilityReduceTransparency, differentiateWithoutColor: environment.accessibilityDifferentiateWithoutColor)
    }

    public var pixelLength: CGFloat { 1.0 / displayScale }

    public var environmentValues: EnvironmentValues {
        var environment = EnvironmentValues()
        apply(to: &environment)
        return environment
    }

    func apply(to environment: inout EnvironmentValues) {
        environment.colorScheme = colorScheme
        environment._colorSchemeContrast = contrast
        environment._accessibilityReduceTransparency = reduceTransparency
        environment._accessibilityDifferentiateWithoutColor = differentiateWithoutColor
        environment.displayScale = displayScale
        environment.allowedDynamicRange = dynamicRange
    }
}

public struct AdaptiveColor: ShapeStyle, Hashable, Sendable {
    private indirect enum Source: Hashable, Sendable {
        case variants(light: PerceptualColor, dark: PerceptualColor, lightHigh: PerceptualColor, darkHigh: PerceptualColor)
        case native(SwiftUI.Color)
        case layered([ThemeDocument.Appearance: PerceptualColor], fallback: AdaptiveColor)
        case token(Palette.Token, in: Palette)
    }

    private let source: Source

    public init(light: PerceptualColor, dark: PerceptualColor, lightIncreasedContrast: PerceptualColor? = nil, darkIncreasedContrast: PerceptualColor? = nil) {
        source = .variants(light: light, dark: dark, lightHigh: lightIncreasedContrast ?? light, darkHigh: darkIncreasedContrast ?? dark)
    }

    public init(uniform: PerceptualColor) { self.init(light: uniform, dark: uniform) }

    public init(_ color: SwiftUI.Color) { source = .native(color) }

    init(overrides: [ThemeDocument.Appearance: PerceptualColor], fallback: Self) { source = .layered(overrides, fallback: fallback) }

    fileprivate init(_ token: Palette.Token, in palette: Palette) { source = .token(token, in: palette) }

    public var light: PerceptualColor { color(for: .light) }
    public var dark: PerceptualColor { color(for: .dark) }
    public var lightIncreasedContrast: PerceptualColor { color(for: .light, contrast: .increased) }
    public var darkIncreasedContrast: PerceptualColor { color(for: .dark, contrast: .increased) }

    fileprivate var reference: (token: Palette.Token, owner: Palette)? {
        switch source {
        case .token(let token, let palette): (token, palette)
        default: nil
        }
    }

    var variesBeyondAppearance: Bool {
        switch source {
        case .variants: false
        case .native: true
        case .layered(_, let fallback): fallback.variesBeyondAppearance
        case .token(.named(let token), let palette): token.variesBeyondAppearance || palette.variesBeyondAppearance
        case .token(_, let palette): palette.variesBeyondAppearance
        }
    }

    public var swiftUIColor: SwiftUI.Color {
        switch source {
        case .native(let color): color
        default: SwiftUI.Color(self)
        }
    }

    public func color(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        color(in: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast).environmentValues)
    }

    public func color(for appearance: ResolvedAppearance) -> PerceptualColor { color(in: appearance.environmentValues) }

    func color(in environment: EnvironmentValues) -> PerceptualColor {
        let documentAppearance = ThemeDocument.Appearance(scheme: environment.colorScheme, contrast: environment.colorSchemeContrast)
        return switch (source, documentAppearance) {
        case (.variants(_, _, let high, _), .lightIncreasedContrast), (.variants(_, _, _, let high), .darkIncreasedContrast): high
        case (.variants(_, let dark, _, _), .dark): dark
        case (.variants(let light, _, _, _), _): light
        case (.native(let color), _): PerceptualColor(resolved: color.resolvedHDR(in: environment))
        case (.layered(let layers, let fallback), _): documentAppearance.layers.reversed().firstNonNil { layer in layers[layer] } ?? fallback.color(in: environment)
        case (.token(.named(let token), let palette), _): palette.resolved(in: environment).drawn(token, in: environment).color
        case (.token(let token, let palette), _): palette.resolved(in: environment)[token]
        }
    }

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> SwiftUI.Color.ResolvedHDR { color(for: colorScheme, contrast: contrast).resolved }

    public func resolved(for appearance: ResolvedAppearance) -> SwiftUI.Color.ResolvedHDR { color(for: appearance).resolved }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        switch source {
        case .native(let color): color.resolvedHDR(in: environment)
        default: color(in: environment).resolved
        }
    }
}

public struct SolvedForeground: ShapeStyle, Hashable, Sendable {
    fileprivate enum Backing: Hashable, Sendable {
        case standalone(AdaptiveColor?)
        case palette(Palette, reference: Palette.Token?)
    }

    fileprivate struct Pairing: Hashable {
        let preferred: PerceptualColor
        let backdrop: PerceptualColor
        let requirement: Contrast
        let viewing: ViewingConditions
    }

    fileprivate static let solutions = Mutex(BoundedCache<Pairing, PerceptualColor>(capacity: 512))

    public let preferred: AdaptiveColor
    public let background: AdaptiveColor?
    public let requirement: Contrast
    private let backing: Backing

    public init(_ preferred: AdaptiveColor, on background: AdaptiveColor, over backing: AdaptiveColor? = nil, requirement: Contrast = .text) {
        self.init(preferred, on: background, backing: .standalone(backing), requirement: requirement)
    }

    fileprivate init(_ preferred: AdaptiveColor, on background: AdaptiveColor?, backing: Backing, requirement: Contrast) {
        self.preferred = preferred
        self.background = background
        self.requirement = requirement
        self.backing = backing
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        let ink = preferred.color(in: environment)
        switch backing {
        case .standalone(let base):
            return background.map { paint in
                let ground = paint.color(in: environment)
                let support = base.map { ground.composited(over: $0.color(in: environment).withAlpha(1)) } ?? ground.withAlpha(1)
                let minimum = requirement.promoted(for: Contrast.Preference(environment.colorSchemeContrast))
                return ink.legible(on: support, requirement: minimum, viewing: .sRGB)
            }?.resolved ?? ink.resolved
        case .palette(let palette, let reference):
            let resolved = palette.resolved(in: environment)
            let surface = environment.surfaceGround
            let support: SurfaceStyle.Ground =
                switch reference {
                case .role(.canvas): .visible(resolved.visibleCanvas)
                case .named(let token): resolved.support(of: .token(token), on: surface, in: environment)
                default: background.map { paint in surface.compositing(paint.color(in: environment), in: resolved) } ?? surface
                }
            return support.resolved(in: resolved).map { ground in
                let minimum = requirement.promoted(for: resolved.promotion.preference, through: resolved.promotion.levels)
                return ink.legible(on: ground, requirement: minimum, viewing: resolved.viewing)
            }?.resolved ?? ink.resolved
        }
    }
}

public struct ResolvedPalette: Hashable, Sendable {
    public struct Adjustment: Hashable, Sendable {
        public let authored: PerceptualColor
        public let solution: Contrast.Solution
        public let requirement: Contrast

        var isVisible: Bool { !solution.isMet || solution.color.alpha != authored.alpha || solution.color.deltaE(to: authored) >= PerceptualColor.jnd }
    }

    private static let nextRevision = Atomic<UInt64>(1)

    public let colors: [SolvedColorScheme.Role: PerceptualColor]
    public let chartSeries: [PerceptualColor]
    public let adjustments: [SolvedColorScheme.Role: Adjustment]
    let visibleCanvas: PerceptualColor
    let viewing: ViewingConditions
    let requirements: [SolvedColorScheme.Role: Contrast]
    let promotion: (preference: Contrast.Preference, levels: [Contrast])
    let tokenOverrides: [String: PerceptualColor]
    let usesNativeColors: Bool
    let appearance: ResolvedAppearance
    let revision = Self.nextRevision.wrappingAdd(1, ordering: .relaxed).oldValue

    public subscript(role: SolvedColorScheme.Role) -> PerceptualColor { colors[role] ?? .clear }

    fileprivate subscript(token: Palette.Token) -> PerceptualColor {
        switch token {
        case .role(let role): self[role]
        case .unadjusted(let role): adjustments[role]?.authored ?? self[role]
        case .chart(let index): chartSeries.indices.contains(index) ? chartSeries[index] : .clear
        case .named(let token): self[token]
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
            || (lhs.colors, lhs.chartSeries, lhs.adjustments, lhs.requirements) == (rhs.colors, rhs.chartSeries, rhs.adjustments, rhs.requirements) && lhs.promotion == rhs.promotion
                && lhs.visibleCanvas == rhs.visibleCanvas && lhs.viewing == rhs.viewing
                && (lhs.tokenOverrides, lhs.usesNativeColors, lhs.appearance) == (rhs.tokenOverrides, rhs.usesNativeColors, rhs.appearance)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(colors)
        hasher.combine(chartSeries)
    }
}

@dynamicMemberLookup public struct Palette: Hashable, Sendable {
    public enum Accent: Hashable, Sendable {
        case system
        case preferred
        case scheme
        case fixed(AdaptiveColor)
    }

    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var standardScheme: SolvedColorScheme = .default
        public var highContrastScheme: SolvedColorScheme? = nil
        public var accentSource: Accent = .scheme
        public var overrides: [SolvedColorScheme.Role: AdaptiveColor] = [:]
        public var tokenOverrides: [String: [ThemeDocument.Appearance: AdaptiveColor]] = [:]
        public var chartOverride: [AdaptiveColor]? = nil
        public var usesNativeColors: Bool = false

        fileprivate var readsSystemColors: Bool { usesNativeColors || accentSource == .system || accentSource == .preferred }

        fileprivate var fixedAccent: AdaptiveColor? {
            switch accentSource {
            case .fixed(let color): color
            case .system, .preferred, .scheme: nil
            }
        }

        fileprivate var variesBeyondAppearance: Bool {
            readsSystemColors || fixedAccent?.variesBeyondAppearance == true || overrides.values.contains(where: \.variesBeyondAppearance)
                || chartOverride?.contains(where: \.variesBeyondAppearance) == true || tokenOverrides.values.contains { layers in layers.values.contains(where: \.variesBeyondAppearance) }
        }
    }

    fileprivate enum Token: Hashable, Sendable {
        case role(SolvedColorScheme.Role)
        case unadjusted(SolvedColorScheme.Role)
        case chart(Int)
        case named(ColorToken)
    }

    private struct Context: Hashable, Sendable {
        let appearance: ResolvedAppearance
        let system: SystemColors?
        let accent: PerceptualColor?
        let overrides: [SolvedColorScheme.Role: PerceptualColor]
        let chart: [PerceptualColor]?
        let named: [String: PerceptualColor]
    }

    private struct Grounding: Hashable, Sendable {
        let palette: Palette
        let fill: PerceptualColor
        let ink: PerceptualColor
    }

    private final class Storage: Equatable, Sendable {
        let configuration: Configuration
        let variesBeyondAppearance: Bool
        let solutions = Mutex(BoundedCache<Context, ResolvedPalette>(capacity: 16))

        init(_ configuration: Configuration) {
            self.configuration = configuration
            variesBeyondAppearance = configuration.variesBeyondAppearance
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool { lhs === rhs || lhs.configuration == rhs.configuration }
    }

    private static let followed: [SolvedColorScheme.Role: SolvedColorScheme.Role] = [.borderFocused: .accent, .borderAccent: .accent, .borderDestructive: .destructive]
    private static let increased = Mutex(BoundedCache<SolvedColorScheme.Configuration, SolvedColorScheme?>(capacity: 16))
    private static let grounded = Mutex(BoundedCache<Grounding, Self>(capacity: 64))

    public static let `default` = Self()
    public static let system = Self(Configuration(accentSource: .system, usesNativeColors: true))

    private var storage: Storage
    var scopedAccent: AdaptiveColor?
    var systemColors: SystemColors?

    public init(_ configuration: Configuration = Configuration()) { storage = Storage(configuration) }

    public init(seeds: SolvedColorScheme.Seeds, variant: SolvedColorScheme.Variant = .fidelity, gamut: Gamut = .displayP3) throws(ColorError) {
        try self.init(Configuration(standardScheme: SolvedColorScheme(.init(seeds: seeds, variant: variant, gamut: gamut))))
    }

    public subscript<Value>(dynamicMember path: WritableKeyPath<Configuration, Value>) -> Value {
        get { storage.configuration[keyPath: path] }
        set {
            var changed = storage.configuration
            changed[keyPath: path] = newValue
            storage = changed == storage.configuration ? storage : Storage(changed)
        }
    }

    fileprivate var variesBeyondAppearance: Bool { storage.variesBeyondAppearance || scopedAccent?.variesBeyondAppearance == true }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(self.accentSource)
        hasher.combine(self.overrides.count)
        hasher.combine(scopedAccent)
    }

    // --- [TOKENS]

    public subscript(role: SolvedColorScheme.Role) -> AdaptiveColor {
        get { AdaptiveColor(.role(role), in: self) }
        set { self.overrides[role] = newValue }
    }

    func applying(_ resolved: ThemeDocument.Resolved) -> Self {
        func grouped<Key: Hashable>(_ layers: [ThemeDocument.Appearance: [Key: PerceptualColor]]) -> [Key: [ThemeDocument.Appearance: PerceptualColor]] {
            Dictionary(uniqueKeysWithValues: Set(layers.values.lazy.flatMap(\.keys)).map { key in (key, layers.compactMapValues { $0[key] }) })
        }
        func replacing(_ configuration: Configuration) -> Self {
            var palette = self
            palette.storage = Storage(configuration)
            return palette
        }
        let base =
            resolved.solvedPalette.map { solved in
                let inherited = storage.configuration
                var configuration = solved.storage.configuration
                configuration.chartOverride = inherited.chartOverride
                configuration.overrides = inherited.overrides.merging(configuration.overrides) { _, solved in solved }
                configuration.tokenOverrides = inherited.tokenOverrides
                return replacing(configuration)
            } ?? self
        let roles = grouped(resolved.document.colors).mapKeyedValues { role, layers in AdaptiveColor(overrides: layers, fallback: AdaptiveColor(.unadjusted(role), in: base)) }
        let tokens = grouped(resolved.document.tokens).mapValues { $0.mapValues(AdaptiveColor.init(uniform:)) }
        var configuration = base.storage.configuration
        configuration.overrides.merge(roles) { _, child in child }
        configuration.tokenOverrides.merge(tokens) { held, own in held.merging(own) { _, child in child } }
        return roles.isEmpty && tokens.isEmpty ? base : replacing(configuration)
    }

    public subscript(token: ColorToken) -> AdaptiveColor {
        get { AdaptiveColor(.named(token), in: self) }
        set { self.tokenOverrides[token.name] = [.all: newValue] }
    }

    public var canvas: AdaptiveColor { self[.canvas] }
    public var surface: AdaptiveColor { self[.surface] }
    public var panel: AdaptiveColor { self[.panel] }
    public var raisedSurface: AdaptiveColor { self[.raisedSurface] }
    public var overlay: AdaptiveColor { self[.overlay] }
    public var primary: AdaptiveColor { self[.primary] }
    public var secondary: AdaptiveColor { self[.secondary] }
    public var muted: AdaptiveColor { self[.muted] }
    public var disabled: AdaptiveColor { self[.disabled] }
    public var border: AdaptiveColor { self[.border] }
    public var borderSubtle: AdaptiveColor { self[.borderSubtle] }
    public var accent: AdaptiveColor { self[.accent] }
    public var accentForeground: AdaptiveColor { self[.accentForeground] }
    public var selected: AdaptiveColor { self[.selected] }
    public var success: AdaptiveColor { self[.success] }
    public var warning: AdaptiveColor { self[.warning] }
    public var destructive: AdaptiveColor { self[.destructive] }
    public var destructiveForeground: AdaptiveColor { self[.destructiveForeground] }
    public var info: AdaptiveColor { self[.info] }
    public var scrim: AdaptiveColor { self[.scrim] }
    public var shadow: AdaptiveColor { self[.shadow] }

    public var chartSeries: [AdaptiveColor] { self.chartOverride ?? self.standardScheme.light.chart.keys.indices.map { index in AdaptiveColor(.chart(index), in: self) } }

    public func grounded(on fill: PerceptualColor) -> Self { grounded(on: fill, in: ResolvedAppearance(colorScheme: ColorScheme(on: fill)).environmentValues) }

    func grounded(on fill: PerceptualColor, in environment: EnvironmentValues) -> Self {
        var inherited = environment
        inherited.colorScheme = ColorScheme(on: fill)
        let palette = resolved(in: inherited)
        let support = fill.composited(over: palette.visibleCanvas)
        let minimum = Contrast.text.promoted(for: palette.promotion.preference, through: palette.promotion.levels)
        let ink = palette[.primary].legible(on: support, requirement: minimum, viewing: palette.viewing)
        return Self.grounded.value(forKey: Grounding(palette: self, fill: fill, ink: ink)) {
            var child = self
            child.scopedAccent = nil
            let ground = AdaptiveColor(uniform: fill)
            let grounds = SolvedColorScheme.Role.surfaces.map { ($0, ground) }
            child.overrides.merge(grounds + [(.accent, AdaptiveColor(uniform: ink))]) { _, replacement in replacement }
            return child
        }
    }

    // --- [RESOLUTION]

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> ResolvedPalette { resolved(for: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast)) }

    public func resolved(for appearance: ResolvedAppearance) -> ResolvedPalette { resolved(in: appearance.environmentValues) }

    func variants(for layer: ThemeDocument.Appearance = .all) -> [(appearance: ThemeDocument.Appearance, palette: ResolvedPalette)] {
        (layer == .all ? ThemeDocument.Appearance.resolvedCases : [layer]).compactMap { appearance in
            appearance.traits.map { traits in (appearance, resolved(for: traits.scheme, contrast: traits.contrast)) }
        }
    }

    public func resolved(in environment: EnvironmentValues) -> ResolvedPalette {
        let configuration = storage.configuration
        let appearance = environment.resolvedAppearance
        let layers = ThemeDocument.Appearance(scheme: appearance.colorScheme, contrast: appearance.contrast).layers.reversed()
        let accent = scopedAccent ?? configuration.overrides[.accent] ?? configuration.fixedAccent
        let requested = configuration.usesNativeColors || (accent == nil && configuration.readsSystemColors)
        let system = requested ? systemColors ?? SystemColorStore.shared.colors : nil
        let sample = system?.sample(in: environment)
        let context = Context(
            appearance: appearance, system: system, accent: accent?.color(in: environment),
            overrides: configuration.overrides.compactMapKeyedValues { role, choice in role == .accent ? nil : choice.color(in: environment) },
            chart: configuration.chartOverride?.map { $0.color(in: environment) },
            named: configuration.tokenOverrides.compactMapValues { choices in layers.firstNonNil { choices[$0] }?.color(in: environment) })
        func solution() -> ResolvedPalette { solved(in: context, system: sample?.colors ?? [:]) }
        return sample?.isReusable == false ? solution() : storage.solutions.value(forKey: context, orInsert: solution)
    }

    private static func increasing(_ scheme: SolvedColorScheme) -> SolvedColorScheme? {
        increased.value(forKey: scheme.configuration) {
            var configuration = scheme.configuration
            configuration.contrast = .increased
            let raised = configuration
            return switch Result(catching: { () throws(ColorError) in try SolvedColorScheme(raised) }) {
            case .success(let scheme): scheme
            case .failure: nil
            }
        }
    }

    static func chartColors(standard: OrderedDictionary<Int, PerceptualColor>, active: OrderedDictionary<Int, PerceptualColor>) -> [PerceptualColor] {
        let unused = active.lazy.filter { entry in standard[entry.key] == nil }.map(\.value)
        var replacements = chain(unused, active.values.cycled()).makeIterator()
        return active.isEmpty ? [] : standard.keys.compactMap { key in active[key] ?? replacements.next() }
    }

    private func solved(in context: Context, system: [SolvedColorScheme.Role: PerceptualColor]) -> ResolvedPalette {
        let configuration = storage.configuration
        let standard = configuration.standardScheme
        let (scheme, preference): (SolvedColorScheme, Contrast.Preference) =
            switch Contrast.Preference(context.appearance.contrast) {
            case .standard: (standard, standard.configuration.contrast)
            case .increased: (configuration.highContrastScheme ?? Self.increasing(standard) ?? standard, .increased)
            }
        let roles = context.appearance.colorScheme == .dark ? scheme.dark : scheme.light
        let active = scheme.configuration
        let policy = active.policy
        let requirements = policy.contrast.mapValues { $0.promoted(for: preference, through: policy.promotion) }
        let (native, gamut) = configuration.usesNativeColors ? (system, Gamut.displayP3) : ([:], active.gamut)
        let overrides = context.overrides
        let sourcedAccent: PerceptualColor? =
            switch configuration.accentSource {
            case .system: system[.accent]
            case .preferred: context.system?.choosesAccent == true ? system[.accent] : nil
            case .scheme, .fixed: nil
            }
        let accent = context.accent ?? sourcedAccent
        var authored = native.merging(overrides) { _, override in override }
        authored[.accent] = accent
        func preferred(_ role: SolvedColorScheme.Role) -> PerceptualColor { authored[role] ?? Self.followed[role].flatMap { authored[$0] } ?? roles[role] }

        // --- [GROUNDS]

        let paints = SolvedColorScheme.Role.surfaces
        let canvas = preferred(.canvas).composited(over: roles[.canvas].withAlpha(1))
        let foreground = preferred(.primary).withAlpha(1)
        let viewing = roles.viewing
        func visible(_ paint: PerceptualColor, for role: SolvedColorScheme.Role) -> PerceptualColor { role == .canvas ? canvas : paint.composited(over: canvas) }
        func separation(_ first: SolvedColorScheme.Role, _ second: SolvedColorScheme.Role) -> Double {
            max(active.separation(of: first, from: second) ?? 0, active.separation(of: second, from: first) ?? 0)
        }
        let movable: [SolvedColorScheme.Role] = paints.filter { role in role != .canvas && overrides[role] == nil && native[role] != nil }
        let fixed: [SolvedColorScheme.Role] = paints.filter { role in !movable.contains(role) }
        var grounds: [SolvedColorScheme.Role: PerceptualColor] = Dictionary(uniqueKeysWithValues: fixed.map { role in (role, preferred(role)) })
        movable.forEach { role in
            let reserved = grounds.mapKeyedValues { other, paint in visible(paint, for: other) }
            let stride = reserved.keys.map { separation(role, $0) }.max() ?? active.distinction
            let steps = (1...paints.count).lazy.map { index in viewing.step(from: canvas, toward: foreground, by: stride * Double(index)).gamutMapped(to: gamut) }
            grounds[role] =
                chain([preferred(role), roles[role]], steps).first { paint in
                    let candidate = paint.composited(over: canvas)
                    let follows = foreground.luminance < canvas.luminance ? candidate.luminance <= canvas.luminance : candidate.luminance >= canvas.luminance
                    return follows && reserved.allSatisfy { other, placed in isDistinct(viewing.distance(from: placed, to: candidate), by: separation(role, other)) }
                } ?? roles[role]
        }
        let backdrops = paints.map { role in visible(grounds[role] ?? roles[role], for: role) }
        let unchanged = zip(paints, backdrops).allSatisfy { role, ground in ground == roles[role] }

        // --- [WASHES]

        func wash(_ role: SolvedColorScheme.Role) -> PerceptualColor {
            switch authored[role] {
            case let paint?: return paint
            case nil:
                let source = policy.inks[role] ?? (role == .shadow ? nil : .primary)
                let ink = source.map(preferred) ?? .black
                let existing = unchanged && ink == (source.map { roles[$0] } ?? .black)
                return existing ? roles[role] : viewing.overlay(ink, over: backdrops, minimumDistance: active.separation(of: role) ?? 0)
            }
        }
        let washes = SolvedColorScheme.Role.overlays.map { role in (role, wash(role)) }
        let chosen = Dictionary(uniqueKeysWithValues: SolvedColorScheme.Role.allCases.map { role in (role, preferred(role)) })
        let unadjusted = chosen.merging(grounds) { _, ground in ground }.merging(washes + [(.shadow, wash(.shadow))]) { _, paint in paint }

        // --- [INKS]

        let labels = SolvedColorScheme.Role.fills.map(\.label)
        let matchesContrast = active.contrast == preference || requirements == policy.contrast
        func corrections() -> [SolvedColorScheme.Role: ResolvedPalette.Adjustment] {
            let holds = matchesContrast && unchanged && washes.allSatisfy { role, paint in paint == roles[role] }
            let inks = requirements.filter { role, _ in
                let isCorrected = role != .accent || preference == .increased
                let isAuthored = !holds || unadjusted[role] != roles[role]
                return isCorrected && isAuthored && !labels.contains(role)
            }
            lazy var evaluation = Contrast.Evaluation(backdrops: backdrops.flatMap { ground in [ground] + washes.map { _, wash in wash.composited(over: ground) } }, view: viewing.corresponding)
            lazy var direction: Contrast.Direction = evaluation.margin(of: .black, .text) > evaluation.margin(of: .white, .text) ? .darker : .lighter
            return inks.mapKeyedValues { role, requirement in
                let ink = unadjusted[role] ?? roles[role]
                let fixed = role == .accent ? context.accent != nil : overrides[role] != nil
                let yields = ink.alpha < 1 && !fixed && native[role] != nil && evaluation.margin(of: ink, requirement) < 1
                let answer = evaluation.solve(requirement, from: yields ? roles[role] : ink, in: gamut, toward: direction)
                let solution = answer.isMet || answer.color.alpha == 1 ? answer : evaluation.solve(requirement, from: ink.composited(over: canvas), in: gamut, toward: direction)
                return ResolvedPalette.Adjustment(authored: ink, solution: solution, requirement: requirement)
            }
        }
        var adjustments = corrections()
        var colors = unadjusted.merging(adjustments.mapValues(\.solution.color)) { _, solved in solved }
        let border = colors[.controlBorder] ?? foreground
        let farthest = backdrops.max { lhs, rhs in viewing.distance(from: canvas, to: lhs) < viewing.distance(from: canvas, to: rhs) } ?? canvas
        let derived = unchanged && border == roles[.controlBorder] ? [:] : policy.borderStrength.filter { role, _ in authored[role] == nil }
        colors.merge(derived.mapValues { strength in farthest.mixed(with: border, ratio: strength).gamutMapped(to: gamut) }) { _, derived in derived }

        // --- [FILLS]

        let changedGround = canvas != roles[.canvas] || foreground != roles[.primary].withAlpha(1)
        SolvedColorScheme.Role.fills.filter { fill in
            let changedState = [fill.hover, fill.pressed].contains { role in authored[role] != nil && authored[role] != roles[role] }
            return changedGround || colors[fill.rest] != roles[fill.rest] || authored[fill.label] != nil || changedState
                || (requirements[fill.label] ?? Contrast()) != (active.contrast(of: fill.label) ?? Contrast())
        }.forEach { fill in
            let minimum = requirements[fill.label] ?? Contrast()
            let label = authored[fill.label]
            let rest = (colors[fill.rest] ?? roles[fill.rest]).composited(over: canvas)
            let solved = rest.fillStates(minimum, foreground: foreground, canvas: canvas, label: label, in: gamut, view: viewing.corresponding) { step, target in
                let role = step == .hover ? fill.hover : fill.pressed
                return authored[role]?.composited(over: canvas) ?? viewing.step(from: rest, toward: target, by: active.separation(of: step) ?? 0).gamutMapped(to: gamut)
            }
            colors[fill.label] = solved.label.color
            colors[fill.hover] = authored[fill.hover] ?? solved.hover
            colors[fill.pressed] = authored[fill.pressed] ?? solved.pressed
            adjustments[fill.label] = requirements[fill.label].map { requirement in ResolvedPalette.Adjustment(authored: label ?? roles[fill.label], solution: solved.label, requirement: requirement) }
        }

        let chart = context.chart ?? Self.chartColors(standard: standard.light.chart, active: roles.chart)
        return ResolvedPalette(
            colors: colors, chartSeries: chart, adjustments: adjustments.filter { _, adjustment in adjustment.isVisible }, visibleCanvas: canvas, viewing: viewing, requirements: requirements,
            promotion: (preference, policy.promotion), tokenOverrides: context.named, usesNativeColors: configuration.usesNativeColors, appearance: context.appearance)
    }

    public func foreground(_ preferred: AdaptiveColor, on background: AdaptiveColor? = nil, requirement: Contrast = .text) -> SolvedForeground {
        let reference = (background?.reference).flatMap { token, owner -> Token? in
            let local = owner.storage === storage && owner.scopedAccent == scopedAccent && owner.systemColors == systemColors
            return switch (local, token) {
            case (true, .role(.canvas)), (true, .named): token
            default: nil
            }
        }
        return SolvedForeground(preferred, on: background, backing: .palette(self, reference: reference), requirement: requirement)
    }

    public func foreground(_ preferred: PerceptualColor, on background: PerceptualColor, requirement: Contrast = .text, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        let palette = resolved(for: ColorScheme(on: background), contrast: contrast)
        let ground = background.composited(over: palette.visibleCanvas)
        let minimum = requirement.promoted(for: Contrast.Preference(contrast))
        return preferred.legible(on: ground, requirement: minimum, viewing: palette.viewing)
    }

    public func foreground(_ preferred: PerceptualColor, on backdrops: [PerceptualColor], requirement: Contrast = .text, contrast: ColorSchemeContrast = .standard) -> Contrast.Solution {
        preferred.withContrast(requirement.promoted(for: Contrast.Preference(contrast)), against: backdrops)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScheme { init(on fill: PerceptualColor) { self = SolvedColorScheme.Mode(canvas: fill) == .dark ? .dark : .light } }

extension PerceptualColor {
    fileprivate func legible(on backdrop: Self, requirement: Contrast, viewing: ViewingConditions) -> Self {
        SolvedForeground.solutions.value(forKey: .init(preferred: self, backdrop: backdrop, requirement: requirement, viewing: viewing)) {
            composited(over: backdrop).withContrast(requirement, against: [backdrop], view: viewing.corresponding).color
        }
    }
}
