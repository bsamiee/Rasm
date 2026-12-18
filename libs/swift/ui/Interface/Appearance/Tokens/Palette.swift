internal import Algorithms
package import AppKit
public import Color
private import Containers
public import CoreFoundation
public import SwiftUI
private import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct ResolvedAppearance: Hashable, Sendable {
    public let colorScheme: ColorScheme
    public let contrast: ColorSchemeContrast
    public let displayScale: CGFloat
    public let dynamicRange: SwiftUI.Image.DynamicRange?
    public let reduceTransparency: Bool
    public let differentiateWithoutColor: Bool

    public init(
        colorScheme: ColorScheme = .dark, contrast: ColorSchemeContrast = .standard, displayScale: CGFloat = 2.0, dynamicRange: SwiftUI.Image.DynamicRange? = nil,
        reduceTransparency: Bool = false, differentiateWithoutColor: Bool = false
    ) {
        self.colorScheme = colorScheme
        self.contrast = contrast
        self.displayScale = displayScale.isFinite && displayScale > 0 ? displayScale : 1.0
        self.dynamicRange = dynamicRange
        self.reduceTransparency = reduceTransparency
        self.differentiateWithoutColor = differentiateWithoutColor
    }

    public init(environment: EnvironmentValues) {
        let scale =
            environment.displayScale.isFinite && environment.displayScale > 0
            ? environment.displayScale : (environment.pixelLength.isFinite && environment.pixelLength > 0 ? 1.0 / environment.pixelLength : 1.0)
        self.init(
            colorScheme: environment.colorScheme, contrast: environment.effectiveColorSchemeContrast, displayScale: scale, dynamicRange: environment.allowedDynamicRange,
            reduceTransparency: environment.accessibilityReduceTransparency, differentiateWithoutColor: environment.accessibilityDifferentiateWithoutColor)
    }

    public var pixelLength: CGFloat { 1.0 / displayScale }

    package var nsAppearance: NSAppearance? { NSAppearance.resolved(for: colorScheme, contrast: contrast) }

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
        case let live? where live.colorScheme == colorScheme && live.colorSchemeContrast == contrast && live.colorSchemeContrastOverride == nil:
            color.resolveHDR(in: live)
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

    public func color(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        color(in: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast).environmentValues)
    }

    public func color(for appearance: ResolvedAppearance) -> PerceptualColor { color(in: appearance.environmentValues) }

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> SwiftUI.Color.ResolvedHDR { color(for: colorScheme, contrast: contrast).resolved }

    public func resolved(for appearance: ResolvedAppearance) -> SwiftUI.Color.ResolvedHDR { color(for: appearance).resolved }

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

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        switch source {
        case .native(let color): ResolvedAppearance(environment: environment).resolveHDR(color, in: environment)
        default: color(in: environment).resolved
        }
    }

    public var swiftUIColor: SwiftUI.Color {
        switch source {
        case .native(let color): color
        default: SwiftUI.Color(self)
        }
    }
}

public struct SolvedForeground: ShapeStyle, Hashable, Sendable {
    public let preferred: AdaptiveColor
    public let background: AdaptiveColor
    public let requirement: ContrastRequirement
    private let backing: AdaptiveColor?

    public init(_ preferred: AdaptiveColor, on background: AdaptiveColor, over backing: AdaptiveColor? = nil, requirement: ContrastRequirement = .text) {
        self.preferred = preferred
        self.background = background
        self.requirement = requirement
        self.backing = backing
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        let ground = background.color(in: environment)
        let base = backing?.color(in: environment).withAlpha(1)
        let backdrop = ground.composited(over: base)
        return preferred.color(in: environment).legible(on: backdrop, requirement: requirement.promoted(for: SchemeContrast(environment.effectiveColorSchemeContrast))).resolved
    }
}

public struct ResolvedPalette: Equatable, Hashable, Sendable {
    public let colors: [Palette.Role: PerceptualColor]
    public let washes: [Palette.InteractionWash: PerceptualColor]
    public let chartSeries: [PerceptualColor]
    fileprivate let unadjusted: [Palette.Role: PerceptualColor]
    let revision: UInt64

    public subscript(role: Palette.Role) -> PerceptualColor { colors[role] ?? .clear }

    public subscript(wash: Palette.InteractionWash) -> PerceptualColor { washes[wash] ?? .clear }

    fileprivate subscript(token: Palette.Token) -> PerceptualColor {
        switch token {
        case .role(let role): self[role]
        case .unadjusted(let role): unadjusted[role] ?? .clear
        case .wash(let wash): self[wash]
        case .chart(let index): chartSeries.indices.contains(index) ? chartSeries[index] : .clear
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.colors == rhs.colors && lhs.washes == rhs.washes && lhs.chartSeries == rhs.chartSeries && lhs.unadjusted == rhs.unadjusted
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(colors)
        hasher.combine(washes)
        hasher.combine(chartSeries)
        hasher.combine(unadjusted)
    }
}

public struct Palette: Equatable, Hashable, Sendable {
    // --- [ROLES]

    public enum Accent: Hashable, Sendable {
        case system
        case scheme
        case fixed(AdaptiveColor)
    }

    public enum Role: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case canvas
        case surface
        case panel
        case raisedSurface
        case overlay
        case primary
        case secondary
        case muted
        case disabled
        case border
        case borderSubtle
        case accent
        case selection
        case success
        case warning
        case destructive
        case info
        case scrim
        case shadow

        fileprivate var schemeKey: SchemeRoleKey {
            switch self {
            case .canvas: .canvas
            case .surface: .surface
            case .panel: .panel
            case .raisedSurface: .elevated
            case .overlay: .overlay
            case .primary: .foreground
            case .secondary: .secondary
            case .muted: .muted
            case .disabled: .disabled
            case .border: .border
            case .borderSubtle: .borderSubtle
            case .accent: .accent
            case .selection: .selected
            case .success: .success
            case .warning: .warning
            case .destructive: .danger
            case .info: .info
            case .scrim: .scrim
            case .shadow: .shadow
            }
        }
    }

    public enum InteractionWash: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case disabledSurface
        case hover
        case pressed
        case highlight
        case selected
        case dangerSurface

        fileprivate var schemeKey: SchemeRoleKey {
            switch self {
            case .disabledSurface: .disabledSurface
            case .hover: .hover
            case .pressed: .pressed
            case .highlight: .highlight
            case .selected: .selected
            case .dangerSurface: .dangerSurface
            }
        }

        fileprivate var ink: Role {
            switch self {
            case .disabledSurface, .hover, .pressed: .primary
            case .highlight, .selected: .accent
            case .dangerSurface: .destructive
            }
        }
    }

    fileprivate enum Token: Hashable, Sendable {
        case role(Role)
        case unadjusted(Role)
        case wash(InteractionWash)
        case chart(Int)
    }

    // --- [STORAGE]

    private enum HighContrast: Equatable, Sendable {
        case standard
        case solved(SolvedColorScheme)

        private static let standardScheme: SolvedColorScheme = {
            let standard = SolvedColorScheme.default
            return
                switch Result(catching: { () throws(ColorError) in
                    try SolvedColorScheme.solve(seeds: standard.seeds, variant: standard.variant, contrast: .high, distinction: standard.distinction, gamut: standard.gamut)
                })
            {
            case .success(let high): high
            case .failure(let error): preconditionFailure("Default high contrast scheme failed verification: \(error)")
            }
        }()

        var scheme: SolvedColorScheme {
            switch self {
            case .standard: Self.standardScheme
            case .solved(let scheme): scheme
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.standard, .standard): true
            default: lhs.scheme == rhs.scheme
            }
        }
    }

    private struct Inputs: Equatable, Sendable {
        let standardScheme: SolvedColorScheme
        let highContrast: HighContrast
        let usesNativeColors: Bool
        var accentSource: Accent
        var overrides: [Role: AdaptiveColor]
        var washOverrides: [InteractionWash: AdaptiveColor]
        var chartOverride: [AdaptiveColor]?

        var readsSystemColors: Bool { usesNativeColors || accentSource == .system }

        var authored: [AdaptiveColor] {
            let accent: [AdaptiveColor] =
                switch accentSource {
                case .fixed(let color): [color]
                case .system, .scheme: []
                }
            return accent + overrides.values + washOverrides.values + (chartOverride ?? [])
        }
    }

    private struct Context: Hashable, Sendable {
        let appearance: ThemeDocument.Appearance
        let system: SystemColors?
        let accent: PerceptualColor?
        let authored: [PerceptualColor]
    }

    private final class Storage: Equatable, Sendable {
        private static let nextRevision = Atomic<UInt64>(1)

        let inputs: Inputs
        let varying: [AdaptiveColor]
        private let cache = Mutex(BoundedCache<Context, ResolvedPalette>(capacity: 16))

        init(_ inputs: Inputs) {
            self.inputs = inputs
            varying = inputs.authored.filter(\.variesBeyondAppearance)
        }

        func resolved(in context: Context, solving solve: (UInt64) -> ResolvedPalette) -> ResolvedPalette {
            cache.withLock { cache in cache.touch(context) }
                ?? {
                    let revision = Self.nextRevision.wrappingAdd(1, ordering: .relaxed).oldValue
                    let solved = solve(revision)
                    cache.withLock { cache in cache[context] = solved }
                    return solved
                }()
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool { lhs === rhs || lhs.inputs == rhs.inputs }
    }

    private static let grounds: [Role] = [.canvas, .surface, .panel, .overlay, .raisedSurface]

    public static let `default` = Self(
        Inputs(standardScheme: .default, highContrast: .standard, usesNativeColors: false, accentSource: .scheme, overrides: [:], washOverrides: [:], chartOverride: nil))
    public static let system = Self(Inputs(standardScheme: .default, highContrast: .standard, usesNativeColors: true, accentSource: .system, overrides: [:], washOverrides: [:], chartOverride: nil))

    private var storage: Storage
    var scopedAccent: AdaptiveColor?
    var systemColors: SystemColors?

    private var inputs: Inputs {
        get { storage.inputs }
        set { storage = Storage(newValue) }
    }

    private init(_ inputs: Inputs) { storage = Storage(inputs) }

    public init(
        standardScheme: SolvedColorScheme, highContrastScheme: SolvedColorScheme, accent: Accent = .scheme, overrides: [Role: AdaptiveColor] = [:],
        washOverrides: [InteractionWash: AdaptiveColor] = [:], chartOverride: [AdaptiveColor]? = nil, usesNativeColors: Bool = false
    ) {
        self.init(
            Inputs(
                standardScheme: standardScheme, highContrast: .solved(highContrastScheme), usesNativeColors: usesNativeColors, accentSource: accent, overrides: overrides, washOverrides: washOverrides,
                chartOverride: chartOverride))
    }

    public init(seeds: SchemeSeeds, variant: SchemeVariant = .fidelity, gamut: ColorGamut = .displayP3) throws(ColorError) {
        let standard = try SolvedColorScheme.solve(seeds: seeds, variant: variant, contrast: .standard, gamut: gamut)
        let high = try SolvedColorScheme.solve(seeds: seeds, variant: variant, contrast: .high, gamut: gamut)
        self.init(standardScheme: standard, highContrastScheme: high)
    }

    public var standardScheme: SolvedColorScheme { inputs.standardScheme }
    public var highContrastScheme: SolvedColorScheme { inputs.highContrast.scheme }
    public var accentSource: Accent {
        get { inputs.accentSource }
        set { inputs.accentSource = newValue }
    }
    public var overrides: [Role: AdaptiveColor] {
        get { inputs.overrides }
        set { inputs.overrides = newValue }
    }
    public var washOverrides: [InteractionWash: AdaptiveColor] {
        get { inputs.washOverrides }
        set { inputs.washOverrides = newValue }
    }
    public var chartOverride: [AdaptiveColor]? {
        get { inputs.chartOverride }
        set { inputs.chartOverride = newValue }
    }

    fileprivate var variesBeyondAppearance: Bool { inputs.readsSystemColors || !storage.varying.isEmpty || scopedAccent?.variesBeyondAppearance == true }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(accentSource)
        hasher.combine(overrides.count)
        hasher.combine(scopedAccent)
    }

    // --- [TOKENS]

    public subscript(role: Role) -> AdaptiveColor {
        get { AdaptiveColor(.role(role), in: self) }
        set { overrides[role] = newValue }
    }

    public subscript(wash: InteractionWash) -> AdaptiveColor {
        get { AdaptiveColor(.wash(wash), in: self) }
        set { washOverrides[wash] = newValue }
    }

    func unresolved(_ role: Role) -> AdaptiveColor { AdaptiveColor(.unadjusted(role), in: self) }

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
    public var selection: AdaptiveColor { self[.selection] }
    public var success: AdaptiveColor { self[.success] }
    public var warning: AdaptiveColor { self[.warning] }
    public var destructive: AdaptiveColor { self[.destructive] }
    public var info: AdaptiveColor { self[.info] }
    public var scrim: AdaptiveColor { self[.scrim] }
    public var shadow: AdaptiveColor { self[.shadow] }

    public var chartSeries: [AdaptiveColor] { chartOverride ?? standardScheme.light.chartIndices.indices.map { index in AdaptiveColor(.chart(index), in: self) } }

    // --- [RESOLUTION]

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> ResolvedPalette {
        resolved(for: ResolvedAppearance(colorScheme: colorScheme, contrast: contrast))
    }

    public func resolved(for appearance: ResolvedAppearance) -> ResolvedPalette { resolved(in: appearance.environmentValues) }

    public func resolved(in environment: EnvironmentValues) -> ResolvedPalette {
        let context = Context(
            appearance: ThemeDocument.Appearance(scheme: environment.colorScheme, contrast: environment.effectiveColorSchemeContrast),
            system: inputs.readsSystemColors ? systemColors ?? SystemColorStore.shared.colors : nil, accent: scopedAccent?.color(in: environment),
            authored: storage.varying.map { color in color.color(in: environment) })
        return storage.resolved(in: context) { revision in solved(in: environment, context: context, revision: revision) }
    }

    private func solved(in environment: EnvironmentValues, context: Context, revision: UInt64) -> ResolvedPalette {
        let inputs = inputs
        let standard = inputs.standardScheme
        let contrast = SchemeContrast(environment.effectiveColorSchemeContrast)
        let scheme = contrast == .high ? inputs.highContrast.scheme : standard
        let roles = environment.colorScheme == .dark ? scheme.dark : scheme.light
        let system = context.system?.colors(for: context.appearance) ?? [:]
        let native = inputs.usesNativeColors ? system : [:]
        let overrides = inputs.overrides.mapValues { color in color.color(in: environment) }
        let configuredAccent: PerceptualColor? =
            switch inputs.accentSource {
            case .system: system[.accent]
            case .scheme: nil
            case .fixed(let color): color.color(in: environment)
            }
        func preferred(_ role: Role) -> PerceptualColor { (role == .accent ? context.accent ?? overrides[role] ?? configuredAccent : overrides[role] ?? native[role]) ?? roles[role.schemeKey] }

        let canvas = preferred(.canvas).withAlpha(1)
        let foreground = preferred(.primary).withAlpha(1)
        func elevated(_ color: PerceptualColor, distance: Double) -> PerceptualColor {
            let opaque = color.composited(over: canvas)
            let sight = SightModel.reference
            let sharesDirection = foreground.luminance < canvas.luminance ? opaque.luminance <= canvas.luminance : opaque.luminance >= canvas.luminance
            return sharesDirection && sight.distance(from: canvas, to: opaque) >= distance ? opaque : sight.toward(canvas, foreground, step: distance)
        }
        let grounds: [Role: PerceptualColor] = Dictionary(
            uniqueKeysWithValues: Self.grounds.enumerated().map { index, role in
                (role, index > 0 && overrides[role] == nil && native[role] != nil ? elevated(preferred(role), distance: Double(index) * standard.distinction) : preferred(role))
            })
        let backdrops = Self.grounds.compactMap { role in grounds[role]?.composited(over: canvas) }

        let authorsGround = inputs.usesNativeColors || Self.grounds.contains { role in overrides[role] != nil }
        let authorsAccent = context.accent != nil || inputs.accentSource != .scheme
        func solvedWash(_ wash: InteractionWash) -> PerceptualColor {
            let distance = standard.separation(role: wash.schemeKey, ground: .canvas) ?? standard.distinction
            return authorsGround || overrides[wash.ink] != nil || (wash.ink == .accent && authorsAccent)
                ? SightModel.reference.wash(preferred(wash.ink), minimumDistance: distance, over: backdrops) : roles[wash.schemeKey]
        }
        let washes: [InteractionWash: PerceptualColor] = Dictionary(
            uniqueKeysWithValues: InteractionWash.allCases.map { wash in
                (wash, inputs.washOverrides[wash]?.color(in: environment) ?? (wash == .selected ? overrides[.selection] : nil) ?? solvedWash(wash))
            })

        let unadjusted: [Role: PerceptualColor] = Dictionary(
            uniqueKeysWithValues: Role.allCases.map { role in (role, grounds[role] ?? (role == .selection ? overrides[role] ?? washes[.selected] : nil) ?? preferred(role)) })
        let adjusts = authorsAccent || inputs.usesNativeColors || !overrides.isEmpty || !inputs.washOverrides.isEmpty
        let washed = backdrops.flatMap { ground in [ground] + InteractionWash.allCases.compactMap { wash in washes[wash]?.composited(over: ground) } }
        let gamut = inputs.usesNativeColors ? ColorGamut.displayP3 : standard.gamut
        func adjusted(_ color: PerceptualColor, for role: Role, requirement: ContrastRequirement) -> PerceptualColor {
            let yields = color.alpha < 1 && overrides[role] == nil && native[role] != nil && !color.meetsMinimum(against: washed, requirement: requirement)
            let solution = (yields ? roles[role.schemeKey] : color).withContrast(against: washed, requirement: requirement, gamut: gamut)
            return switch solution {
            case .closest(let closest, _) where closest.alpha < 1: color.composited(over: canvas).withContrast(against: washed, requirement: requirement, gamut: gamut).color
            default: solution.color
            }
        }
        let colors: [Role: PerceptualColor] = Dictionary(
            uniqueKeysWithValues: unadjusted.map { role, color in
                let requirement = adjusts && (role != .accent || contrast == .high) ? standard.requirement(for: role.schemeKey) : nil
                return (role, requirement.map { requirement in adjusted(color, for: role, requirement: requirement.promoted(for: contrast)) } ?? color)
            })

        let series = Dictionary(uniqueKeysWithValues: zip(roles.chartIndices, roles.chart))
        let chart = zip(standard.light.chartIndices, roles.chart.cycled()).map { index, repeated in series[index] ?? repeated }
        return ResolvedPalette(
            colors: colors, washes: washes, chartSeries: inputs.chartOverride?.map { color in color.color(in: environment) } ?? chart, unadjusted: unadjusted, revision: revision)
    }

    public func foreground(_ preferred: AdaptiveColor, on background: AdaptiveColor, requirement: ContrastRequirement = .text) -> SolvedForeground {
        SolvedForeground(preferred, on: background, over: canvas, requirement: requirement)
    }

    public func foreground(_ preferred: PerceptualColor, on background: PerceptualColor, requirement: ContrastRequirement = .text, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        let ground =
            background.alpha == 1 ? background : background.composited(over: canvas.color(for: SolvedColorScheme.mode(for: background) == .dark ? .dark : .light, contrast: contrast).withAlpha(1))
        return preferred.legible(on: ground, requirement: requirement.promoted(for: SchemeContrast(contrast)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SchemeContrast {
    public init(_ contrast: ColorSchemeContrast) {
        self =
            switch contrast {
            case .increased: .high
            case .standard: .standard
            @unknown default: .standard
            }
    }
}

extension PerceptualColor {
    fileprivate func legible(on backdrop: Self, requirement: ContrastRequirement) -> Self { composited(over: backdrop).withContrast(against: [backdrop], requirement: requirement).color }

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
}

extension ColorGradient {
    public func sampledStops(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> [SwiftUI.Gradient.Stop] {
        sampledColors(maximumDeltaE: maximumDeltaE).map { sample in SwiftUI.Gradient.Stop(color: sample.color.swiftUIColor, location: CGFloat(sample.location)) }
    }

    public func shapeStyle(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> AnyShapeStyle {
        let swiftUIGradient = SwiftUI.Gradient(stops: sampledStops(maximumDeltaE: maximumDeltaE))
        switch geometry {
        case .linear(let angleDegrees):
            let radians = angleDegrees.isFinite ? Angle.degrees(90 - constrainAngle(angleDegrees)).radians : 0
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
                    angle: .degrees(angleDegrees.isFinite ? constrainAngle(angleDegrees) : 0)))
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
                    smoothsColors: grid.smoothsColors, colorSpace: grid.colorSpace == .perceptual ? .perceptual : .device))
        }
    }
}
