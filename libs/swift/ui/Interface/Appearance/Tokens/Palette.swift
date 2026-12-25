internal import Algorithms
private import AppKit
public import Color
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
            colorScheme: environment.colorScheme, contrast: environment.effectiveColorSchemeContrast, displayScale: environment.displayScale, dynamicRange: environment.allowedDynamicRange,
            reduceTransparency: environment.accessibilityReduceTransparency, differentiateWithoutColor: environment.accessibilityDifferentiateWithoutColor)
    }

    public var pixelLength: CGFloat { 1.0 / displayScale }

    private var nsAppearance: NSAppearance? { NSAppearance.resolved(for: colorScheme, contrast: contrast) }

    var documentAppearance: ThemeDocument.Appearance { ThemeDocument.Appearance(scheme: colorScheme, contrast: contrast) }

    public var environmentValues: EnvironmentValues {
        var environment = EnvironmentValues()
        environment.colorScheme = colorScheme
        environment.colorSchemeContrastOverride = contrast
        environment.displayScale = displayScale
        environment.allowedDynamicRange = dynamicRange
        return environment
    }

    public func resolveHDR(_ color: SwiftUI.Color, in environment: EnvironmentValues? = nil) -> SwiftUI.Color.ResolvedHDR {
        switch environment {
        case let live? where live.colorScheme == colorScheme && live.colorSchemeContrast == contrast && live.colorSchemeContrastOverride == nil: color.resolveHDR(in: live)
        default: resolveOverriddenHDR(color, in: environment)
        }
    }

    public func resolvePerceptual(_ color: SwiftUI.Color, in environment: EnvironmentValues? = nil) -> PerceptualColor { PerceptualColor(resolved: resolveHDR(color, in: environment)) }

    private func resolveOverriddenHDR(_ color: SwiftUI.Color, in base: EnvironmentValues?) -> SwiftUI.Color.ResolvedHDR {
        var target = base ?? EnvironmentValues()
        target.colorScheme = colorScheme
        target.colorSchemeContrastOverride = contrast
        target.displayScale = displayScale
        target.allowedDynamicRange = dynamicRange
        let resolved = color.resolveHDR(in: target)
        return contrast == target.colorSchemeContrast ? resolved : resolveAppKitContrastFallback(color, target: target, resolved: resolved)
    }

    private func resolveAppKitContrastFallback(_ color: SwiftUI.Color, target: EnvironmentValues, resolved: SwiftUI.Color.ResolvedHDR) -> SwiftUI.Color.ResolvedHDR {
        var baseline = target
        baseline.colorSchemeContrastOverride = target.colorSchemeContrast
        let baselineResolved = color.resolveHDR(in: baseline)
        return resolved != baselineResolved ? resolved : resolveNativeAppKitColor(color, systemContrast: target.colorSchemeContrast, fallback: resolved)
    }

    private func resolveNativeAppKitColor(_ color: SwiftUI.Color, systemContrast: ColorSchemeContrast, fallback: SwiftUI.Color.ResolvedHDR) -> SwiftUI.Color.ResolvedHDR {
        let native = NSColor(color)
        let desired = nsAppearance.flatMap { appearance in native.resolvedPerceptualColor(in: appearance) }
        let standard = NSAppearance.resolved(for: colorScheme, contrast: systemContrast).flatMap { appearance in native.resolvedPerceptualColor(in: appearance) }
        return switch (desired, standard) {
        case (let overridden?, let baseColor?) where overridden != baseColor:
            PerceptualColor(xyz: overridden.xyz, alpha: overridden.alpha, headroom: fallback.headroom.map(Double.init) ?? overridden.headroom).resolved
        default: fallback
        }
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

    fileprivate var variesBeyondAppearance: Bool {
        switch source {
        case .variants: false
        case .native: true
        case .layered(_, let fallback): fallback.variesBeyondAppearance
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
        let appearance = ResolvedAppearance(environment: environment)
        let documentAppearance = appearance.documentAppearance
        return switch (source, documentAppearance) {
        case (.variants(_, _, let high, _), .lightIncreasedContrast), (.variants(_, _, _, let high), .darkIncreasedContrast): high
        case (.variants(_, let dark, _, _), .dark): dark
        case (.variants(let light, _, _, _), _): light
        case (.native(let color), _): appearance.resolvePerceptual(color, in: environment)
        case (.layered(let layers, let fallback), _): documentAppearance.layers.reversed().firstNonNil { layer in layers[layer] } ?? fallback.color(in: environment)
        case (.token(let token, let palette), _): palette.resolved(in: environment)[token]
        }
    }

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> SwiftUI.Color.ResolvedHDR { color(for: colorScheme, contrast: contrast).resolved }

    public func resolved(for appearance: ResolvedAppearance) -> SwiftUI.Color.ResolvedHDR { color(for: appearance).resolved }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        switch source {
        case .native(let color): ResolvedAppearance(environment: environment).resolveHDR(color, in: environment)
        default: color(in: environment).resolved
        }
    }
}

public struct SolvedForeground: ShapeStyle, Hashable, Sendable {
    fileprivate struct Pairing: Hashable {
        let preferred: PerceptualColor
        let backdrop: PerceptualColor
        let requirement: Contrast
    }

    fileprivate static let solutions = Mutex(BoundedCache<Pairing, PerceptualColor>(capacity: 512))

    public let preferred: AdaptiveColor
    public let background: AdaptiveColor
    public let requirement: Contrast
    private let backing: AdaptiveColor?

    public init(_ preferred: AdaptiveColor, on background: AdaptiveColor, over backing: AdaptiveColor? = nil, requirement: Contrast = .text) {
        self.preferred = preferred
        self.background = background
        self.requirement = requirement
        self.backing = backing
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        let ground = background.color(in: environment)
        let base = backing?.color(in: environment).withAlpha(1)
        let backdrop = base.map(ground.composited) ?? ground.withAlpha(1)
        return preferred.color(in: environment).legible(on: backdrop, requirement: requirement.promoted(for: Contrast.Preference(environment.effectiveColorSchemeContrast))).resolved
    }
}

public struct ResolvedPalette: Hashable, Sendable {
    private static let nextRevision = Atomic<UInt64>(1)

    public let colors: [SolvedColorScheme.Role: PerceptualColor]
    public let chartSeries: [PerceptualColor]
    fileprivate let unadjusted: [SolvedColorScheme.Role: PerceptualColor]
    let revision = Self.nextRevision.wrappingAdd(1, ordering: .relaxed).oldValue

    public subscript(role: SolvedColorScheme.Role) -> PerceptualColor { colors[role] ?? .clear }

    fileprivate subscript(token: Palette.Token) -> PerceptualColor {
        switch token {
        case .role(let role): self[role]
        case .unadjusted(let role): unadjusted[role] ?? .clear
        case .chart(let index): chartSeries.indices.contains(index) ? chartSeries[index] : .clear
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision || (lhs.colors, lhs.chartSeries, lhs.unadjusted) == (rhs.colors, rhs.chartSeries, rhs.unadjusted) }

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
        public var chartOverride: [AdaptiveColor]? = nil
        public var usesNativeColors: Bool = false

        fileprivate var readsSystemColors: Bool { usesNativeColors || accentSource == .system || accentSource == .preferred }

        fileprivate var authored: [AdaptiveColor] {
            let accent: [AdaptiveColor] =
                switch accentSource {
                case .fixed(let color): [color]
                case .system, .preferred, .scheme: []
                }
            return accent + overrides.values + (chartOverride ?? [])
        }
    }

    fileprivate enum Token: Hashable, Sendable {
        case role(SolvedColorScheme.Role)
        case unadjusted(SolvedColorScheme.Role)
        case chart(Int)
    }

    private struct Context: Hashable, Sendable {
        let appearance: ThemeDocument.Appearance
        let system: SystemColors?
        let accent: PerceptualColor?
        let authored: [PerceptualColor]
    }

    private struct Grounding: Hashable, Sendable {
        let palette: Palette
        let fill: PerceptualColor
    }

    private final class Storage: Equatable, Sendable {
        let configuration: Configuration
        let varying: [AdaptiveColor]
        let solutions = Mutex(BoundedCache<Context, ResolvedPalette>(capacity: 16))

        init(_ configuration: Configuration) {
            self.configuration = configuration
            varying = configuration.authored.filter(\.variesBeyondAppearance)
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool { lhs === rhs || lhs.configuration == rhs.configuration }
    }

    static let grounds: [SolvedColorScheme.Role] = [.canvas, .surface, .panel, .overlay, .raisedSurface]
    private static let washes: [SolvedColorScheme.Role] = [.disabledSurface, .hover, .pressed, .highlight, .selected, .destructiveSurface]
    private static let followed: [SolvedColorScheme.Role: SolvedColorScheme.Role] = [.borderFocused: .accent, .borderAccent: .accent, .borderDestructive: .destructive]
    private static let fills: [(label: SolvedColorScheme.Role, rest: SolvedColorScheme.Role, hover: SolvedColorScheme.Role, pressed: SolvedColorScheme.Role)] = [
        (.primaryForeground, .primary, .primaryHover, .primaryPressed), (.accentForeground, .accent, .accentHover, .accentPressed),
        (.destructiveForeground, .destructive, .destructiveHover, .destructivePressed)
    ]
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
            storage = Storage(changed)
        }
    }

    fileprivate var variesBeyondAppearance: Bool { storage.configuration.readsSystemColors || !storage.varying.isEmpty || scopedAccent?.variesBeyondAppearance == true }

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

    func unresolved(_ role: SolvedColorScheme.Role) -> AdaptiveColor { AdaptiveColor(.unadjusted(role), in: self) }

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

    public func grounded(on fill: PerceptualColor) -> Self {
        Self.grounded.value(forKey: Grounding(palette: self, fill: fill)) {
            var palette = self
            palette.scopedAccent = nil
            palette.overrides.merge(Self.grounds.map { ground in (ground, AdaptiveColor(uniform: fill)) }) { _, ground in ground }
            palette.overrides[.accent] = AdaptiveColor(uniform: foreground(primary.color(for: ColorScheme(on: fill)), on: fill))
            return palette
        }
    }

    // --- [RESOLUTION]

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> ResolvedPalette { resolved(for: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast)) }

    public func resolved(for appearance: ResolvedAppearance) -> ResolvedPalette { resolved(in: appearance.environmentValues) }

    public func resolved(in environment: EnvironmentValues) -> ResolvedPalette {
        let context = Context(
            appearance: ThemeDocument.Appearance(scheme: environment.colorScheme, contrast: environment.effectiveColorSchemeContrast),
            system: storage.configuration.readsSystemColors ? systemColors ?? SystemColorStore.shared.colors : nil, accent: scopedAccent?.color(in: environment),
            authored: storage.varying.map { color in color.color(in: environment) })
        return storage.solutions.value(forKey: context) { solved(in: environment, context: context) }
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

    private func solved(in environment: EnvironmentValues, context: Context) -> ResolvedPalette {
        let configuration = storage.configuration
        let standard = configuration.standardScheme
        let contrast = Contrast.Preference(environment.effectiveColorSchemeContrast)
        let highContrast = contrast == .increased ? configuration.highContrastScheme ?? Self.increasing(standard) : nil
        let roles = (highContrast ?? standard)[environment.colorScheme == .dark ? .dark : .light]
        let system = context.system?.colors(for: context.appearance) ?? [:]
        let (native, gamut) = configuration.usesNativeColors ? (system, Gamut.displayP3) : ([:], standard.configuration.gamut)
        let overrides = configuration.overrides.mapValues { color in color.color(in: environment) }
        let sourcedAccent: PerceptualColor? =
            switch configuration.accentSource {
            case .system: system[.accent]
            case .preferred: context.system?.choosesAccent == true ? system[.accent] : nil
            case .scheme: nil
            case .fixed(let color): color.color(in: environment)
            }
        let accent = context.accent ?? overrides[.accent] ?? sourcedAccent
        var authored = native.merging(overrides) { _, override in override }
        authored[.accent] = accent
        func preferred(_ role: SolvedColorScheme.Role) -> PerceptualColor { authored[role] ?? Self.followed[role].flatMap { followed in authored[followed] } ?? roles[role] }

        // --- [GROUNDS]

        let (canvas, foreground) = (preferred(.canvas).withAlpha(1), preferred(.primary).withAlpha(1))
        func elevated(_ color: PerceptualColor, distance: Double) -> PerceptualColor {
            let opaque = color.composited(over: canvas)
            let sharesDirection = foreground.luminance < canvas.luminance ? opaque.luminance <= canvas.luminance : opaque.luminance >= canvas.luminance
            return sharesDirection && roles.viewing.distance(from: canvas, to: opaque) >= distance ? opaque : roles.viewing.step(from: canvas, toward: foreground, by: distance)
        }
        let grounds = Self.grounds.enumerated().map { index, role in
            (role, index > 0 && overrides[role] == nil && native[role] != nil ? elevated(preferred(role), distance: Double(index) * standard.configuration.distinction) : preferred(role))
        }
        let backdrops = grounds.map { _, ground in ground.composited(over: canvas) }

        // --- [WASHES]

        let authorsGround = configuration.usesNativeColors || Self.grounds.contains { role in overrides[role] != nil }
        let washes = Self.washes.map { role in
            let ink = standard.configuration.policy.inks[role] ?? .primary
            let distance = standard.configuration.separation(of: role) ?? standard.configuration.distinction
            let isSolved = !authorsGround && overrides[ink] == nil && (ink != .accent || accent == nil)
            return (role, authored[role] ?? (isSolved ? roles[role] : roles.viewing.wash(preferred(ink), over: backdrops, minimumDistance: distance)))
        }

        // --- [INKS]

        let unadjusted = Dictionary(uniqueKeysWithValues: SolvedColorScheme.Role.allCases.map { role in (role, preferred(role)) }).merging(grounds + washes) { _, solved in solved }
        let washed = backdrops.flatMap { ground in [ground] + washes.map { _, wash in wash.composited(over: ground) } }
        let direction: Contrast.Direction = PerceptualColor.black.margin(.text, against: washed) > PerceptualColor.white.margin(.text, against: washed) ? .darker : .lighter
        let isSolved = authored.isEmpty && (contrast == .standard || highContrast != nil)
        func requirement(_ role: SolvedColorScheme.Role) -> Contrast? { standard.configuration.contrast(of: role)?.promoted(for: contrast) }
        func adjusted(_ color: PerceptualColor, for role: SolvedColorScheme.Role, requirement: Contrast) -> PerceptualColor {
            let yields = color.alpha < 1 && overrides[role] == nil && native[role] != nil && !color.meets(requirement, against: washed)
            let solution = (yields ? roles[role] : color).withContrast(requirement, against: washed, in: gamut, toward: direction)
            return solution.isMet || solution.color.alpha == 1 ? solution.color : color.composited(over: canvas).withContrast(requirement, against: washed, in: gamut, toward: direction).color
        }
        let labels = Set(Self.fills.map(\.label))
        let inks = unadjusted.map { role, color in
            let keepsColor = isSolved || labels.contains(role) || role == .accent && contrast == .standard
            return (role, (keepsColor ? nil : requirement(role)).map { requirement in adjusted(color, for: role, requirement: requirement) } ?? color)
        }
        let colors = Dictionary(uniqueKeysWithValues: inks)
        let farthest = backdrops.max { lhs, rhs in roles.viewing.distance(from: canvas, to: lhs) < roles.viewing.distance(from: canvas, to: rhs) } ?? canvas
        let borders = standard.configuration.policy.borderStrength.compactMap { role, strength in
            authorsGround && authored[role] == nil ? (role, farthest.mixed(with: colors[.controlBorder] ?? foreground, ratio: strength).gamutMapped(to: gamut)) : nil
        }

        // --- [FILLS]

        func states(resting: PerceptualColor, label: SolvedColorScheme.Role) -> (label: PerceptualColor, hover: PerceptualColor, pressed: PerceptualColor) {
            let level = requirement(label) ?? .text
            func margin(_ color: PerceptualColor, on ground: PerceptualColor) -> Double { color.margin(level, against: [ground]) }
            func stepped(toward target: PerceptualColor, for role: SolvedColorScheme.Role) -> PerceptualColor {
                roles.viewing.step(from: resting, toward: target, by: standard.configuration.separation(of: role) ?? 0).gamutMapped(to: gamut)
            }
            let ink = margin(foreground, on: resting) > margin(canvas, on: resting) ? foreground : canvas
            let holds = margin(ink, on: stepped(toward: ink, for: .pressed)) >= 1
            let target = holds ? ink : ink.luminance > resting.luminance ? PerceptualColor.black : .white
            let (hover, pressed) = (stepped(toward: target, for: .hover), stepped(toward: target, for: .pressed))
            return (ink.withContrast(level, against: [resting, hover, pressed], in: gamut).color, hover, pressed)
        }
        let fills = Self.fills.flatMap { fill in
            let resting = colors[fill.rest] ?? .clear
            let solved =
                resting == roles[fill.rest] ? (label: roles[fill.label], hover: roles[fill.hover], pressed: roles[fill.pressed]) : states(resting: resting.composited(over: canvas), label: fill.label)
            return [(fill.label, solved.label), (fill.hover, solved.hover), (fill.pressed, solved.pressed)].filter { role, _ in authored[role] == nil }
        }

        let chart = zip(standard.light.chart.keys, roles.chart.values.cycled()).map { index, repeated in roles.chart[index] ?? repeated }
        return ResolvedPalette(
            colors: colors.merging(borders + fills) { _, solved in solved }, chartSeries: configuration.chartOverride?.map { color in color.color(in: environment) } ?? chart,
            unadjusted: unadjusted.merging(borders + fills) { _, solved in solved })
    }

    public func foreground(_ preferred: AdaptiveColor, on background: AdaptiveColor, requirement: Contrast = .text) -> SolvedForeground {
        SolvedForeground(preferred, on: background, over: canvas, requirement: requirement)
    }

    public func foreground(_ preferred: PerceptualColor, on background: PerceptualColor, requirement: Contrast = .text, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        let ground = background.alpha == 1 ? background : background.composited(over: canvas.color(for: ColorScheme(on: background), contrast: contrast).withAlpha(1))
        return preferred.legible(on: ground, requirement: requirement.promoted(for: Contrast.Preference(contrast)))
    }

    public func foreground(_ preferred: PerceptualColor, on backdrops: [PerceptualColor], requirement: Contrast = .text, contrast: ColorSchemeContrast = .standard) -> Contrast.Solution {
        preferred.withContrast(requirement.promoted(for: Contrast.Preference(contrast)), against: backdrops)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScheme { init(on fill: PerceptualColor) { self = SolvedColorScheme.Mode(canvas: fill) == .dark ? .dark : .light } }

extension Contrast.Preference {
    public init(_ contrast: ColorSchemeContrast) {
        self =
            switch contrast {
            case .increased: .increased
            case .standard: .standard
            @unknown default: .standard
            }
    }
}

extension PerceptualColor {
    public init(resolved: SwiftUI.Color.ResolvedHDR) {
        self.init(
            gamut: .sRGB, linear: SIMD3(Double(resolved.linearRed), Double(resolved.linearGreen), Double(resolved.linearBlue)), alpha: Double(resolved.opacity),
            headroom: resolved.headroom.map(Double.init))
    }

    public var resolved: SwiftUI.Color.ResolvedHDR {
        let rgb = linear(.sRGB)
        return SwiftUI.Color.ResolvedHDR(.init(colorSpace: .sRGBLinear, red: Float(rgb.x), green: Float(rgb.y), blue: Float(rgb.z), opacity: Float(alpha)), headroom: headroom.map(Float.init))
    }

    public var swiftUIColor: SwiftUI.Color { SwiftUI.Color(resolved) }

    fileprivate func legible(on backdrop: Self, requirement: Contrast) -> Self {
        SolvedForeground.solutions.value(forKey: .init(preferred: self, backdrop: backdrop, requirement: requirement)) {
            composited(over: backdrop).withContrast(requirement, against: [backdrop]).color
        }
    }
}

extension ColorGradient {
    public func sampledStops(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> [SwiftUI.Gradient.Stop] {
        approximated(in: .encoded(.sRGB), maximumDeltaE: maximumDeltaE).stops.map { stop in SwiftUI.Gradient.Stop(color: stop.color.swiftUIColor, location: CGFloat(stop.location)) }
    }
}

extension GradientFill {
    public func shapeStyle(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> AnyShapeStyle {
        let swiftUIGradient = SwiftUI.Gradient(stops: gradient.sampledStops(maximumDeltaE: maximumDeltaE))
        switch geometry {
        case .linear(let angleDegrees):
            let radians = angleDegrees.isFinite ? Angle.degrees(90 - angleDegrees).radians : 0
            let direction = SIMD2(cos(radians), sin(radians))
            let length = (abs(direction.x) + abs(direction.y)) / 2
            let dx = direction.x * length
            let dy = direction.y * length
            return AnyShapeStyle(LinearGradient(gradient: swiftUIGradient, startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 + dy), endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 - dy)))
        case .radial(let center, let startRatio, let endRatio):
            let start = startRatio.isFinite ? max(0, startRatio) / 2 : 0
            let end = endRatio.isFinite ? max(start, endRatio / 2) : max(start, 0.5)
            return AnyShapeStyle(
                EllipticalGradient(
                    gradient: swiftUIGradient, center: UnitPoint(x: center.x.isFinite ? center.x : 0.5, y: center.y.isFinite ? center.y : 0.5), startRadiusFraction: start, endRadiusFraction: end))
        case .angular(let center, let angleDegrees):
            return AnyShapeStyle(
                AngularGradient(
                    gradient: swiftUIGradient, center: UnitPoint(x: center.x.isFinite ? center.x : 0.5, y: center.y.isFinite ? center.y : 0.5),
                    angle: .degrees(angleDegrees.isFinite ? angleDegrees : 0)))
        case .mesh(let grid):
            let locations: MeshGradient.Locations =
                switch grid.points.first?.handles {
                case nil: .points(grid.points.map { point in SIMD2<Float>(point.position) })
                case .some:
                    .bezierPoints(
                        grid.points.compactMap { point in
                            point.handles.map { handles in
                                MeshGradient.BezierPoint(
                                    position: SIMD2(point.position), leadingControlPoint: SIMD2(handles.leading), topControlPoint: SIMD2(handles.top), trailingControlPoint: SIMD2(handles.trailing),
                                    bottomControlPoint: SIMD2(handles.bottom))
                            }
                        })
                }
            return AnyShapeStyle(
                MeshGradient(
                    width: grid.columns, height: grid.rows, locations: locations, colors: .colors(grid.points.map(\.color.swiftUIColor)), background: grid.background.swiftUIColor,
                    smoothsColors: grid.smoothsColors, colorSpace: grid.interpolation == .perceptual ? .perceptual : .device))
        }
    }
}
