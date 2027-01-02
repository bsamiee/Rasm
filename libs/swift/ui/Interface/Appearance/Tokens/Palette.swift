internal import Algorithms
internal import CasePaths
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
        environment.displayScale = displayScale
        apply(to: &environment)
        return environment
    }

    func apply(to environment: inout EnvironmentValues) {
        environment.colorScheme = colorScheme
        environment._colorSchemeContrast = contrast
        environment._accessibilityReduceTransparency = reduceTransparency
        environment._accessibilityDifferentiateWithoutColor = differentiateWithoutColor
        environment.allowedDynamicRange = dynamicRange
    }
}

public struct AdaptiveColor: ShapeStyle, Hashable, Sendable {
    @CasePathable @dynamicMemberLookup fileprivate indirect enum Source: Hashable, Sendable {
        case uniform(PerceptualColor)
        case variants(light: PerceptualColor, dark: PerceptualColor, lightHigh: PerceptualColor, darkHigh: PerceptualColor)
        case native(SwiftUI.Color)
        case layered([ThemeDocument.Appearance: PerceptualColor], fallback: AdaptiveColor)
        case token(Palette.Token, in: Palette)
    }

    private let source: Source

    public init(light: PerceptualColor, dark: PerceptualColor, lightIncreasedContrast: PerceptualColor? = nil, darkIncreasedContrast: PerceptualColor? = nil) {
        let high = (light: lightIncreasedContrast ?? light, dark: darkIncreasedContrast ?? dark)
        source = light == dark && high == (light, dark) ? .uniform(light) : .variants(light: light, dark: dark, lightHigh: high.light, darkHigh: high.dark)
    }

    public init(uniform: PerceptualColor) { source = .uniform(uniform) }
    public init(_ color: SwiftUI.Color) { source = .native(color) }
    init(overrides: [ThemeDocument.Appearance: PerceptualColor], fallback: Self) { source = .layered(overrides, fallback: fallback) }
    fileprivate init(_ token: Palette.Token, in palette: Palette) { source = .token(token, in: palette) }

    public var light: PerceptualColor { color(for: .light) }
    public var dark: PerceptualColor { color(for: .dark) }
    public var lightIncreasedContrast: PerceptualColor { color(for: .light, contrast: .increased) }
    public var darkIncreasedContrast: PerceptualColor { color(for: .dark, contrast: .increased) }

    fileprivate var readsEnvironment: Bool {
        switch source {
        case .uniform, .variants: false
        case .native, .token: true
        case .layered(let layers, let fallback): fallback.readsEnvironment && ThemeDocument.Appearance.resolvedCases.contains { appearance in !appearance.layers.contains { layers[$0] != nil } }
        }
    }

    fileprivate var reference: (token: Palette.Token, owner: Palette)? { source.token.map { ($0.0, $0.1) } }
    public var swiftUIColor: SwiftUI.Color { source.native ?? SwiftUI.Color(self) }

    public func color(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        color(in: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast).environmentValues)
    }

    public func color(for appearance: ResolvedAppearance) -> PerceptualColor { color(in: appearance.environmentValues) }

    func color(in environment: EnvironmentValues) -> PerceptualColor {
        lazy var appearance = ThemeDocument.Appearance(scheme: environment.colorScheme, contrast: environment.colorSchemeContrast)
        return switch source {
        case .uniform(let color): color
        case .variants(let light, let dark, let lightHigh, let darkHigh):
            switch appearance {
            case .lightIncreasedContrast: lightHigh
            case .darkIncreasedContrast: darkHigh
            case .dark: dark
            case .all, .light: light
            }
        case .native(let color): PerceptualColor(resolved: color.resolvedHDR(in: environment))
        case .layered(let layers, let fallback): appearance.layers.reversed().firstNonNil { layer in layers[layer] } ?? fallback.color(in: environment)
        case .token(.named(let token), let palette): palette.resolved(in: environment).drawn(token, in: environment).color
        case .token(let token, let palette): palette.resolved(in: environment)[token]
        }
    }

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> SwiftUI.Color.ResolvedHDR { color(for: colorScheme, contrast: contrast).resolved }
    public func resolved(for appearance: ResolvedAppearance) -> SwiftUI.Color.ResolvedHDR { color(for: appearance).resolved }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR { source.native?.resolvedHDR(in: environment) ?? color(in: environment).resolved }
}

@MemberwiseInit(.fileprivate) public struct SolvedForeground: ShapeStyle, Hashable, Sendable {
    fileprivate enum Backing: Hashable, Sendable {
        case standalone(AdaptiveColor?)
        case palette(Palette, reference: Palette.Token?)
    }

    fileprivate enum Pairing: Hashable {
        case composited(PerceptualColor, on: PerceptualColor, requirement: Contrast, viewing: ViewingConditions)
        case shared(PerceptualColor, on: [PerceptualColor], requirement: Contrast, viewing: ViewingConditions)
    }

    fileprivate static let solutions = Mutex(
        BoundedCache<Pairing, Contrast.Solution>(capacity: SolvedColorScheme.Role.allCases.count * SolvedColorScheme.Role.surfaces.count * ThemeDocument.Appearance.resolvedCases.count))

    @Init(label: "_") public let preferred: AdaptiveColor
    @Init(label: "on") public let background: AdaptiveColor?
    @Init(.fileprivate) private let backing: Backing
    public let requirement: Contrast

    public init(_ preferred: AdaptiveColor, on background: AdaptiveColor, over backing: AdaptiveColor? = nil, requirement: Contrast = .text) {
        self.init(preferred, on: background, backing: .standalone(backing), requirement: requirement)
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        let ink = preferred.color(in: environment)
        switch backing {
        case .standalone(let base):
            return background.map { paint in
                let ground = paint.color(in: environment)
                let support = base.map { ground.composited(over: $0.color(in: environment).withAlpha(1)) } ?? ground.withAlpha(1)
                let minimum = requirement.promoted(for: Contrast.Preference(environment.colorSchemeContrast))
                return ink.legible(on: support, requirement: minimum, viewing: .sRGB).color
            }?.resolved ?? ink.resolved
        case .palette(let palette, let reference):
            let resolved = palette.resolved(in: environment)
            let surface = environment.surfaceGround
            let support: SurfaceStyle.Ground =
                switch reference {
                case .role(.canvas): .visible(resolved.visibleCanvas)
                case .named(let token): resolved.support(of: .token(token), on: surface, in: environment)
                case .role, .chart, .unadjusted, nil: background.map { paint in surface.compositing(paint.color(in: environment), in: resolved) } ?? surface
                }
            return support.resolved(in: resolved).map { ground in ink.legible(on: ground, requirement: resolved.promoted(requirement), viewing: resolved.viewing).color }?.resolved ?? ink.resolved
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
    public let schemeError: ColorError?
    let visibleCanvas: PerceptualColor
    let viewing: ViewingConditions
    let requirements: [SolvedColorScheme.Role: Contrast]
    let promotion: (preference: Contrast.Preference, levels: [Contrast])
    let tokenOverrides: [String: PerceptualColor]
    let usesNativeColors: Bool
    public let appearance: ResolvedAppearance
    let revision = Self.nextRevision.wrappingAdd(1, ordering: .relaxed).oldValue

    public subscript(role: SolvedColorScheme.Role) -> PerceptualColor { colors[role] ?? .clear }

    func promoted(_ requirement: Contrast) -> Contrast { requirement.promoted(for: promotion.preference, through: promotion.levels) }

    func foreground(_ preferred: PerceptualColor, on backdrops: [PerceptualColor], requirement: Contrast = .text) -> Contrast.Solution {
        let minimum = promoted(requirement)
        return SolvedForeground.solutions.value(forKey: .shared(preferred, on: backdrops, requirement: minimum, viewing: viewing)) {
            preferred.withContrast(minimum, against: backdrops, view: viewing.corresponding)
        }
    }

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
                && lhs.schemeError == rhs.schemeError && lhs.visibleCanvas == rhs.visibleCanvas && lhs.viewing == rhs.viewing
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
        public var cachedAppearances: Int = 16
    }

    fileprivate enum Token: Hashable, Sendable {
        case role(SolvedColorScheme.Role)
        case unadjusted(SolvedColorScheme.Role)
        case chart(Int)
        case named(ColorToken)
    }

    private struct Ground: Equatable, Sendable {
        let fill: AdaptiveColor
        let ink: AdaptiveColor
    }

    private struct Context: Hashable, Sendable {
        let appearance: ResolvedAppearance
        let system: SystemColors?
        let accent: PerceptualColor?
        let ground: PerceptualColor?
        let roles: [SolvedColorScheme.Role: PerceptualColor]?
        let chart: [Int: PerceptualColor]?
        let named: [String: PerceptualColor]?
    }

    private final class Storage: Sendable {
        let configuration: Configuration
        let dynamicRoles: [SolvedColorScheme.Role: AdaptiveColor]
        let dynamicChart: [Int: AdaptiveColor]
        let dynamicTokens: [String: [ThemeDocument.Appearance: AdaptiveColor]]
        let solutions: Mutex<BoundedCache<Context, ResolvedPalette>>
        private let increased: Mutex<Result<SolvedColorScheme, ColorError>?>

        init(_ configuration: Configuration) {
            self.configuration = configuration
            dynamicRoles = configuration.overrides.filter { role, color in role != .accent && color.readsEnvironment }
            dynamicChart = Dictionary(uniqueKeysWithValues: (configuration.chartOverride ?? []).enumerated().compactMap { index, color in color.readsEnvironment ? (index, color) : nil })
            dynamicTokens = configuration.tokenOverrides.filter { $0.value.values.contains(where: \.readsEnvironment) }
            solutions = Mutex(BoundedCache(capacity: configuration.cachedAppearances))
            increased = Mutex(configuration.highContrastScheme.map { .success($0) })
        }

        var highContrast: Result<SolvedColorScheme, ColorError> {
            increased.withLock { held in
                switch held {
                case let scheme?: return scheme
                case nil:
                    var raised = configuration.standardScheme.configuration
                    raised.contrast = .increased
                    let scheme = Result { () throws(ColorError) in try SolvedColorScheme(raised) }
                    held = scheme
                    return scheme
                }
            }
        }
    }

    public static let `default` = Self()
    public static let system = Self(Configuration(accentSource: .system, usesNativeColors: true))

    private static let followed: [SolvedColorScheme.Role: SolvedColorScheme.Role] = [.borderFocused: .accent, .borderAccent: .accent, .borderDestructive: .destructive]

    private var storage: Storage
    private var ground: Ground?
    var scopedAccent: AdaptiveColor?
    var systemColors: SystemColors?

    public init(_ configuration: Configuration = Configuration()) { storage = Storage(configuration) }

    public init(seeds: SolvedColorScheme.Seeds, variant: SolvedColorScheme.Variant = .fidelity, gamut: Gamut = .displayP3) throws(ColorError) {
        try self.init(Configuration(standardScheme: SolvedColorScheme(.init(seeds: seeds, variant: variant, gamut: gamut))))
    }

    private var configuration: Configuration {
        get {
            ground.map { ground in
                var result = storage.configuration
                result.overrides = result.overrides.grounded(on: ground.fill)
                result.overrides[.accent] = ground.ink
                return result
            } ?? storage.configuration
        }
        set { (storage, ground) = newValue == configuration ? (storage, ground) : (Storage(newValue), nil) }
    }

    public subscript<Value>(dynamicMember path: WritableKeyPath<Configuration, Value>) -> Value {
        get { configuration[keyPath: path] }
        set { configuration[keyPath: path] = newValue }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scopedAccent == rhs.scopedAccent && lhs.systemColors == rhs.systemColors && (lhs.storage === rhs.storage && lhs.ground == rhs.ground || lhs.configuration == rhs.configuration)
    }

    public func hash(into hasher: inout Hasher) {
        let base = storage.configuration
        hasher.combine(base.standardScheme.configuration.seeds)
        hasher.combine(base.accentSource)
        hasher.combine(base.usesNativeColors)
        hasher.combine(ground?.ink ?? base.overrides[.accent])
        hasher.combine(ground?.fill ?? base.overrides[.canvas])
        hasher.combine(scopedAccent)
        hasher.combine(systemColors)
    }

    // --- [TOKENS]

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

    public var chartSeries: [AdaptiveColor] { storage.configuration.chartOverride ?? storage.configuration.standardScheme.light.chart.keys.indices.map { AdaptiveColor(.chart($0), in: self) } }

    public subscript(role: SolvedColorScheme.Role) -> AdaptiveColor {
        get { AdaptiveColor(.role(role), in: self) }
        set { self.overrides[role] = newValue }
    }

    public subscript(token: ColorToken) -> AdaptiveColor {
        get { AdaptiveColor(.named(token), in: self) }
        set { self.tokenOverrides[token.name] = [.all: newValue] }
    }

    public func grounded(on fill: PerceptualColor) -> Self { grounded(on: fill, in: ResolvedAppearance(colorScheme: ColorScheme(on: fill)).environmentValues) }

    func grounded(on fill: PerceptualColor, in environment: EnvironmentValues) -> Self {
        var inherited = environment
        inherited.colorScheme = ColorScheme(on: fill)
        let palette = resolved(in: inherited)
        let support = fill.composited(over: palette.visibleCanvas)
        let ink = palette[.primary].legible(on: support, requirement: palette.promoted(.text), viewing: palette.viewing).color
        var child = self
        child.scopedAccent = nil
        child.ground = Ground(fill: AdaptiveColor(uniform: fill), ink: AdaptiveColor(uniform: ink))
        return child
    }

    func applying(_ resolved: ThemeDocument.Resolved) -> Self {
        func grouped<Key: Hashable>(_ layers: [ThemeDocument.Appearance: [Key: PerceptualColor]]) -> [Key: [ThemeDocument.Appearance: PerceptualColor]] {
            Dictionary(uniqueKeysWithValues: Set(layers.values.lazy.flatMap(\.keys)).map { key in (key, layers.compactMapValues { $0[key] }) })
        }
        func replacing(_ configuration: Configuration) -> Self {
            var palette = self
            palette.configuration = configuration
            return palette
        }
        let base =
            resolved.solvedPalette.map { solved in
                let inherited = configuration
                var configuration = solved.configuration
                configuration.cachedAppearances = inherited.cachedAppearances
                configuration.chartOverride = inherited.chartOverride
                configuration.overrides = inherited.overrides.merging(configuration.overrides) { _, solved in solved }
                configuration.tokenOverrides = inherited.tokenOverrides
                return replacing(configuration)
            } ?? self
        let roles = grouped(resolved.document.colors).mapKeyedValues { role, layers in AdaptiveColor(overrides: layers, fallback: AdaptiveColor(.unadjusted(role), in: base)) }
        let tokens = grouped(resolved.document.tokens).mapValues { $0.mapValues(AdaptiveColor.init(uniform:)) }
        var configuration = base.configuration
        configuration.overrides.merge(roles) { _, child in child }
        configuration.tokenOverrides.merge(tokens) { held, own in held.merging(own) { _, child in child } }
        return roles.isEmpty && tokens.isEmpty ? base : replacing(configuration)
    }

    // --- [RESOLUTION]

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> ResolvedPalette { resolved(for: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast)) }
    public func resolved(for appearance: ResolvedAppearance) -> ResolvedPalette { resolved(in: appearance.environmentValues) }

    public func resolved(in environment: EnvironmentValues) -> ResolvedPalette {
        let configuration = storage.configuration
        let appearance = environment.resolvedAppearance
        let source = (scopedAccent ?? ground?.ink ?? configuration.overrides[.accent]).map(Accent.fixed) ?? configuration.accentSource
        lazy var native = systemColors ?? SystemColorStore.shared.colors
        let (accent, systemAccent): (PerceptualColor?, Bool) =
            switch source {
            case .fixed(let color): (color.color(in: environment), false)
            case .system: (nil, true)
            case .preferred: (nil, native.choosesAccent)
            case .scheme: (nil, false)
            }
        let system = configuration.usesNativeColors || systemAccent ? native : nil
        let sample = system?.sample(in: environment)
        lazy var layers = ThemeDocument.Appearance(scheme: appearance.colorScheme, contrast: appearance.contrast).layers.reversed()
        func role(_ key: SolvedColorScheme.Role, _ choice: AdaptiveColor) -> PerceptualColor? {
            key == .accent || ground != nil && SolvedColorScheme.Role.surfaces.contains(key) ? nil : choice.color(in: environment)
        }
        func named(_ choices: [ThemeDocument.Appearance: AdaptiveColor]) -> PerceptualColor? { layers.firstNonNil { choices[$0] }?.color(in: environment) }
        let context = Context(
            appearance: appearance, system: system, accent: accent, ground: ground?.fill.color(in: environment),
            roles: storage.dynamicRoles.isEmpty ? nil : storage.dynamicRoles.compactMapKeyedValues(role),
            chart: storage.dynamicChart.isEmpty ? nil : storage.dynamicChart.mapValues { $0.color(in: environment) },
            named: storage.dynamicTokens.isEmpty ? nil : storage.dynamicTokens.compactMapValues(named))
        func solution() -> ResolvedPalette {
            let overrides = configuration.overrides.compactMapKeyedValues { key, choice in context.roles?[key] ?? role(key, choice) }.grounded(on: context.ground)
            let chart = configuration.chartOverride?.enumerated().map { index, choice in context.chart?[index] ?? choice.color(in: environment) }
            let tokens = configuration.tokenOverrides.compactMapKeyedValues { key, choices in context.named?[key] ?? named(choices) }
            let native = sample?.colors ?? [:]
            return solved(in: context, system: native, accent: systemAccent ? native[.accent] : accent, overrides: overrides, chart: chart, named: tokens)
        }
        return sample?.isReusable == false ? solution() : storage.solutions.value(forKey: context, orInsert: solution)
    }

    public func foreground(_ preferred: AdaptiveColor, on background: AdaptiveColor? = nil, requirement: Contrast = .text) -> SolvedForeground {
        let reference = (background?.reference).flatMap { token, owner -> Token? in
            let local = owner.storage === storage && owner == self
            return switch (local, token) {
            case (true, .role(.canvas)), (true, .named): token
            case (false, _), (true, .role), (true, .chart), (true, .unadjusted): nil
            }
        }
        return SolvedForeground(preferred, on: background, backing: .palette(self, reference: reference), requirement: requirement)
    }

    public func foreground(_ preferred: PerceptualColor, on background: PerceptualColor, requirement: Contrast = .text, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        let palette = resolved(for: ColorScheme(on: background), contrast: contrast)
        let ground = background.composited(over: palette.visibleCanvas)
        return preferred.legible(on: ground, requirement: palette.promoted(requirement), viewing: palette.viewing).color
    }

    public func foreground(_ preferred: PerceptualColor, on backdrops: [PerceptualColor], requirement: Contrast = .text, contrast: ColorSchemeContrast = .standard) -> Contrast.Solution {
        preferred.withContrast(requirement.promoted(for: Contrast.Preference(contrast)), against: backdrops)
    }

    func variants(for layer: ThemeDocument.Appearance = .all) -> [(appearance: ThemeDocument.Appearance, palette: ResolvedPalette)] {
        (layer == .all ? ThemeDocument.Appearance.resolvedCases : [layer]).compactMap { appearance in
            appearance.descriptor.traits.map { traits in (appearance, resolved(for: traits.scheme, contrast: traits.contrast)) }
        }
    }

    static func chartColors(standard: OrderedDictionary<Int, PerceptualColor>, active: OrderedDictionary<Int, PerceptualColor>) -> [PerceptualColor] {
        let unused = active.lazy.filter { entry in standard[entry.key] == nil }.map(\.value)
        var replacements = chain(unused, active.values.cycled()).makeIterator()
        return active.isEmpty ? [] : standard.keys.compactMap { key in active[key] ?? replacements.next() }
    }

    private func solved(
        in context: Context, system: [SolvedColorScheme.Role: PerceptualColor], accent: PerceptualColor?, overrides: [SolvedColorScheme.Role: PerceptualColor], chart: [PerceptualColor]?,
        named: [String: PerceptualColor]
    ) -> ResolvedPalette {
        let configuration = storage.configuration
        let standard = configuration.standardScheme
        let (scheme, preference, failure): (SolvedColorScheme, Contrast.Preference, ColorError?) =
            switch Contrast.Preference(context.appearance.contrast) {
            case .standard: (standard, standard.configuration.contrast, nil)
            case .increased:
                switch storage.highContrast {
                case .success(let raised): (raised, .increased, nil)
                case .failure(let error): (standard, .increased, error)
                }
            }
        let roles = context.appearance.colorScheme == .dark ? scheme.dark : scheme.light
        let active = scheme.configuration
        let policy = active.policy
        let requirements = policy.contrast.mapValues { $0.promoted(for: preference, through: policy.promotion) }
        let (native, gamut) = configuration.usesNativeColors ? (system, Gamut.displayP3) : ([:], active.gamut)
        var authored = native.merging(overrides) { _, override in override }
        authored[.accent] = accent
        func preferred(_ role: SolvedColorScheme.Role) -> PerceptualColor { authored[role] ?? Self.followed[role].flatMap { authored[$0] } ?? roles[role] }

        let paints = SolvedColorScheme.Role.surfaces
        let canvas = preferred(.canvas).composited(over: roles[.canvas].withAlpha(1))
        let foreground = preferred(.primary).withAlpha(1)
        let viewing = roles.viewing
        func visible(_ paint: PerceptualColor, for role: SolvedColorScheme.Role) -> PerceptualColor { role == .canvas ? canvas : paint.composited(over: canvas) }
        func separation(_ first: SolvedColorScheme.Role, _ second: SolvedColorScheme.Role) -> Double {
            max(active.separation(of: first, from: second) ?? 0, active.separation(of: second, from: first) ?? 0)
        }
        let (fixed, movable) = paints.partitioned { role in role != .canvas && overrides[role] == nil && native[role] != nil }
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

        func overlay(_ role: SolvedColorScheme.Role) -> PerceptualColor {
            switch authored[role] {
            case let paint?: return paint
            case nil:
                let source = policy.inks[role] ?? (role == .shadow ? nil : .primary)
                let ink = source.map(preferred) ?? .black
                let existing = unchanged && ink == (source.map { roles[$0] } ?? .black)
                return existing ? roles[role] : viewing.overlay(ink, over: backdrops, minimumDistance: active.separation(of: role) ?? 0)
            }
        }
        let overlays = SolvedColorScheme.Role.overlays.map { role in (role, overlay(role)) }
        let chosen = Dictionary(uniqueKeysWithValues: SolvedColorScheme.Role.allCases.map { role in (role, preferred(role)) })
        let unadjusted = chosen.merging(grounds) { _, ground in ground }.merging(overlays + [(.shadow, overlay(.shadow))]) { _, paint in paint }

        let labels = SolvedColorScheme.Role.fills.map(\.label)
        let matchesContrast = active.contrast == preference || requirements == policy.contrast
        func corrections() -> [SolvedColorScheme.Role: ResolvedPalette.Adjustment] {
            let holds = matchesContrast && unchanged && overlays.allSatisfy { role, paint in paint == roles[role] }
            let inks = requirements.filter { role, _ in
                let isCorrected = role != .accent || preference == .increased
                let isAuthored = !holds || unadjusted[role] != roles[role]
                return isCorrected && isAuthored && !labels.contains(role)
            }
            lazy var evaluation = Contrast.Evaluation(
                backdrops: backdrops.flatMap { ground in [ground] + overlays.map { _, overlay in overlay.composited(over: ground) } }, view: viewing.corresponding)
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
            adjustments[fill.label] = requirements[fill.label].map { requirement in ResolvedPalette.Adjustment(authored: solved.ink, solution: solved.label, requirement: requirement) }
        }

        let series = chart ?? Self.chartColors(standard: standard.light.chart, active: roles.chart)
        return ResolvedPalette(
            colors: colors, chartSeries: series, adjustments: adjustments.filter { _, adjustment in adjustment.isVisible }, schemeError: failure, visibleCanvas: canvas, viewing: viewing,
            requirements: requirements, promotion: (preference, policy.promotion), tokenOverrides: named, usesNativeColors: configuration.usesNativeColors, appearance: context.appearance)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScheme { init(on fill: PerceptualColor) { self = SolvedColorScheme.Mode(canvas: fill) == .dark ? .dark : .light } }

extension Dictionary where Key == SolvedColorScheme.Role {
    fileprivate func grounded(on fill: Value?) -> Self { fill.map { paint in merging(Key.surfaces.lazy.map { ($0, paint) }) { _, replacement in replacement } } ?? self }
}

extension PerceptualColor {
    func legible(on backdrop: Self, requirement: Contrast, viewing: ViewingConditions) -> Contrast.Solution {
        SolvedForeground.solutions.value(forKey: .composited(self, on: backdrop, requirement: requirement, viewing: viewing)) {
            composited(over: backdrop).withContrast(requirement, against: [backdrop], view: viewing.corresponding)
        }
    }
}

extension SolvedColorScheme.Role {
    var title: LocalizedStringResource {
        switch self {
        case .canvas: .canvas
        case .surface: .surface
        case .panel: .panel
        case .overlay: .overlay
        case .raisedSurface: .raisedSurface
        case .disabledSurface: .disabledSurface
        case .hover: .hover
        case .pressed: .pressed
        case .highlight: .highlight
        case .selected: .selected
        case .destructiveSurface: .destructiveSurface
        case .primary: .primaryText
        case .secondary: .secondaryText
        case .muted: .mutedText
        case .accent: .accent
        case .success: .success
        case .warning: .warning
        case .destructive: .destructive
        case .info: .information
        case .disabled: .disabledText
        case .controlBorder: .controlBorder
        case .borderFocused: .focusedBorder
        case .borderAccent: .accentBorder
        case .borderDestructive: .destructiveBorder
        case .primaryForeground: .textOnPrimary
        case .primaryHover: .primaryHovered
        case .primaryPressed: .primaryPressed
        case .accentForeground: .textOnAccent
        case .accentHover: .accentHovered
        case .accentPressed: .accentPressed
        case .destructiveForeground: .textOnDestructive
        case .destructiveHover: .destructiveHovered
        case .destructivePressed: .destructivePressed
        case .borderSubtle: .subtleBorder
        case .border: .border
        case .scrim: .scrim
        case .shadow: .shadow
        }
    }
}

extension SolvedColorScheme.Variant {
    var title: LocalizedStringResource {
        switch self {
        case .fidelity: .fidelity
        case .tonal: .tonal
        case .vibrant: .vibrant
        case .monochrome: .monochrome
        }
    }
}

extension EnvironmentValues {
    mutating func show(_ traits: (scheme: ColorScheme, contrast: ColorSchemeContrast), reducesTransparency: Bool) {
        var appearance = resolvedAppearance
        (appearance.colorScheme, appearance.contrast, appearance.reduceTransparency) = (traits.scheme, traits.contrast, reducesTransparency)
        appearance.apply(to: &self)
    }
}
