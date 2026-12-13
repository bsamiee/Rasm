internal import Algorithms
private import AppKit
public import Color
internal import Encoding
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct AdaptiveColor: ShapeStyle, Hashable, Sendable {
    private enum Source: Hashable, Sendable {
        case variants(light: PerceptualColor, dark: PerceptualColor, lightHigh: PerceptualColor, darkHigh: PerceptualColor)
        case native(SwiftUI.Color)
        indirect case layered([ThemeDocument.Appearance: PerceptualColor], fallback: AdaptiveColor)
        indirect case elevation(preferred: AdaptiveColor, canvas: AdaptiveColor, ink: AdaptiveColor, distance: Double)
        indirect case wash(ink: AdaptiveColor, grounds: [AdaptiveColor], distance: Double)
        indirect case contrasted(
            ink: AdaptiveColor, opaque: AdaptiveColor?, grounds: [AdaptiveColor], washes: [AdaptiveColor], requirement: ContrastRequirement, gamut: ColorGamut, increasedOnly: Bool)
    }

    private let source: Source

    public init(light: PerceptualColor, dark: PerceptualColor, lightIncreasedContrast: PerceptualColor? = nil, darkIncreasedContrast: PerceptualColor? = nil) {
        source = .variants(light: light, dark: dark, lightHigh: lightIncreasedContrast ?? light, darkHigh: darkIncreasedContrast ?? dark)
    }

    public init(uniform: PerceptualColor) { self.init(light: uniform, dark: uniform) }

    public init(_ color: SwiftUI.Color) { source = .native(color) }

    fileprivate var variants: Self {
        Self(light: light, dark: dark, lightIncreasedContrast: lightIncreasedContrast, darkIncreasedContrast: darkIncreasedContrast)
    }

    public var light: PerceptualColor { color(for: .light) }
    public var dark: PerceptualColor { color(for: .dark) }
    public var lightIncreasedContrast: PerceptualColor { color(for: .light, contrast: .increased) }
    public var darkIncreasedContrast: PerceptualColor { color(for: .dark, contrast: .increased) }

    init(overrides: [ThemeDocument.Appearance: PerceptualColor], fallback: Self) { source = .layered(overrides, fallback: fallback) }

    fileprivate init(elevating preferred: Self, above canvas: Self, toward ink: Self, distance: Double) { source = .elevation(preferred: preferred, canvas: canvas, ink: ink, distance: distance) }

    init(washing ink: Self, over grounds: [Self], distance: Double) { source = .wash(ink: ink, grounds: grounds, distance: distance) }

    fileprivate init(contrasting ink: Self, opaque: Self?, on grounds: [Self], washes: [Self], requirement: ContrastRequirement, gamut: ColorGamut, increasedOnly: Bool) {
        source = .contrasted(ink: ink, opaque: opaque, grounds: grounds, washes: washes, requirement: requirement, gamut: gamut, increasedOnly: increasedOnly)
    }

    public func color(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> PerceptualColor { color(in: Self.environment(for: colorScheme, contrast: contrast)) }

    static func environment(for colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> EnvironmentValues {
        var environment = EnvironmentValues()
        environment.colorScheme = colorScheme
        environment._colorSchemeContrast = contrast
        return environment
    }

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> SwiftUI.Color.ResolvedHDR { color(for: colorScheme, contrast: contrast).resolved }

    func color(in environment: EnvironmentValues) -> PerceptualColor {
        let appearance = ThemeDocument.Appearance(scheme: environment.colorScheme, contrast: environment.colorSchemeContrast)
        switch (source, appearance) {
        case (.variants(_, _, let high, _), .lightIncreasedContrast), (.variants(_, _, _, let high), .darkIncreasedContrast): return high
        case (.variants(_, let dark, _, _), .dark): return dark
        case (.variants(let light, _, _, _), _): return light
        case (.native(let color), _): return PerceptualColor(resolved: color.resolveHDR(in: environment))
        case (.layered(let layers, let fallback), _): return appearance.layers.reversed().firstNonNil { layer in layers[layer] } ?? fallback.color(in: environment)
        case (.elevation(let preferred, let base, let ink, let distance), _):
            let canvas = base.color(in: environment).withAlpha(1)
            let foreground = ink.color(in: environment).withAlpha(1)
            let color = preferred.color(in: environment).composited(over: canvas)
            let sight = SightModel.reference
            let darker = foreground.luminance < canvas.luminance
            let sharesDirection = darker ? color.luminance <= canvas.luminance : color.luminance >= canvas.luminance
            return sharesDirection && sight.distance(from: canvas, to: color) >= distance ? color : sight.toward(canvas, foreground, step: distance)
        case (.wash(let ink, let grounds, let distance), _): return SightModel.reference.wash(ink.color(in: environment), minimumDistance: distance, over: Self.backdrops(grounds, in: environment))
        case (.contrasted(let ink, let opaque, let grounds, let washes, let requirement, let gamut, let increasedOnly), _):
            let preferred = ink.color(in: environment)
            let contrast = SchemeContrast(environment.colorSchemeContrast)
            return increasedOnly && contrast == .standard
                ? preferred
                : {
                    let grounds = Self.backdrops(grounds, in: environment)
                    let washes = washes.map { wash in wash.color(in: environment) }
                    let backdrops = grounds.flatMap { ground in [ground] + washes.map { wash in wash.composited(over: ground) } }
                    let promoted = requirement.promoted(for: contrast)
                    // AppKit differentiates labels by opacity. Forcing them opaque erases the hierarchy.
                    let candidate: PerceptualColor =
                        switch opaque {
                        case let fallback? where preferred.alpha < 1 && !preferred.meetsMinimum(against: backdrops, requirement: promoted): fallback.color(in: environment)
                        default: preferred
                        }
                    let adjusted = candidate.withContrast(against: backdrops, requirement: promoted, gamut: gamut)
                    return switch adjusted {
                    case .closest(let color, _) where color.alpha < 1: preferred.composited(over: grounds.first ?? .clear).withContrast(against: backdrops, requirement: promoted, gamut: gamut).color
                    default: adjusted.color
                    }
                }()
        }
    }

    private static func backdrops(_ grounds: [Self], in environment: EnvironmentValues) -> [PerceptualColor] {
        let values = grounds.map { color in color.color(in: environment) }
        let canvas = (values.first ?? .clear).withAlpha(1)
        return values.map { color in color.composited(over: canvas) }
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.ResolvedHDR {
        switch source {
        case .native(let color): color.resolveHDR(in: environment)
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
        return preferred.color(in: environment).legible(on: backdrop, requirement: requirement.promoted(for: SchemeContrast(environment.colorSchemeContrast))).resolved
    }
}

public struct ResolvedPalette: Equatable, Hashable, Sendable {
    public let colors: [Palette.Role: PerceptualColor]
    public let washes: [Palette.InteractionWash: PerceptualColor]
    public let chartSeries: [PerceptualColor]

    public subscript(role: Palette.Role) -> PerceptualColor { colors[role] ?? .clear }

    public subscript(wash: Palette.InteractionWash) -> PerceptualColor { washes[wash] ?? .clear }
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

        fileprivate var native: AdaptiveColor? {
            let color: NSColor? =
                switch self {
                case .canvas: .textBackgroundColor
                case .surface: .controlBackgroundColor
                case .panel, .raisedSurface: .windowBackgroundColor
                case .overlay: .underPageBackgroundColor
                case .primary: .labelColor
                case .secondary: .secondaryLabelColor
                case .muted: .tertiaryLabelColor
                case .disabled: .disabledControlTextColor
                case .border, .borderSubtle: .separatorColor
                case .success: .systemGreen
                case .warning: .systemOrange
                case .destructive: .systemRed
                case .info: .systemTeal
                case .accent, .selection, .scrim, .shadow: nil
                }
            return color.map { color in AdaptiveColor(SwiftUI.Color(nsColor: color)) }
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
    }

    // --- [STORAGE]

    // Materialize AppKit roles together. Authored colors still resolve in their view's environment.
    struct SystemColors: Hashable, Sendable {
        let native: [Role: AdaptiveColor]
        private(set) var colors: [Role: AdaptiveColor] = [:]
        private(set) var washes: [InteractionWash: AdaptiveColor] = [:]

        init(accent: AdaptiveColor, reusing previous: Self? = nil) {
            let sampled = Dictionary(uniqueKeysWithValues: Role.allCases.compactMap { role in
                (role == .accent ? accent : role.native?.variants).map { color in (role, color) }
            })
            switch previous {
            case let previous? where previous.native == sampled:
                self = previous
                return
            default: native = sampled
            }
            var palette = Theme.system.colors
            palette.systemColors = self
            washes = Dictionary(uniqueKeysWithValues: InteractionWash.allCases.map { wash in (wash, palette[wash].variants) })
            palette.systemColors = self
            colors = Dictionary(uniqueKeysWithValues: Role.allCases.map { role in (role, palette[role].variants) })
        }
    }

    private static let grounds: [Role] = [.canvas, .surface, .panel, .overlay, .raisedSurface]

    public static let `default`: Self = {
        let standard = SolvedColorScheme.default
        return
            switch Result(catching: { () throws(ColorError) in
                try SolvedColorScheme.solve(seeds: standard.seeds, variant: standard.variant, contrast: .high, distinction: standard.distinction, gamut: standard.gamut)
            })
        {
        case .success(let high): Self(standardScheme: standard, highContrastScheme: high)
        case .failure(let error): preconditionFailure("Default high contrast scheme failed verification: \(error)")
        }
    }()

    public let standardScheme: SolvedColorScheme
    public let highContrastScheme: SolvedColorScheme
    public var accentSource: Accent
    public var overrides: [Role: AdaptiveColor]
    public var washOverrides: [InteractionWash: AdaptiveColor]
    public var chartOverride: [AdaptiveColor]?
    private let usesNativeColors: Bool
    private let usesSystemSchemes: Bool
    var scopedAccent: AdaptiveColor?
    var systemColors: SystemColors?

    private var system: SystemColors? {
        usesSystemSchemes && scopedAccent == nil && accentSource == .system && overrides.isEmpty && washOverrides.isEmpty ? systemColors : nil
    }

    public init(
        standardScheme: SolvedColorScheme, highContrastScheme: SolvedColorScheme, accent: Accent = .scheme, overrides: [Role: AdaptiveColor] = [:],
        washOverrides: [InteractionWash: AdaptiveColor] = [:], chartOverride: [AdaptiveColor]? = nil, usesNativeColors: Bool = false
    ) {
        self.standardScheme = standardScheme
        self.highContrastScheme = highContrastScheme
        accentSource = accent
        self.overrides = overrides
        self.washOverrides = washOverrides
        self.chartOverride = chartOverride
        self.usesNativeColors = usesNativeColors
        usesSystemSchemes = usesNativeColors && standardScheme == Self.default.standardScheme && highContrastScheme == Self.default.highContrastScheme
    }

    public init(seeds: SchemeSeeds, variant: SchemeVariant = .fidelity, gamut: ColorGamut = .displayP3) throws(ColorError) {
        let standard = try SolvedColorScheme.solve(seeds: seeds, variant: variant, contrast: .standard, gamut: gamut)
        let high = try SolvedColorScheme.solve(seeds: seeds, variant: variant, contrast: .high, gamut: gamut)
        self.init(standardScheme: standard, highContrastScheme: high)
    }

    // --- [TOKENS]

    public subscript(role: Role) -> AdaptiveColor {
        get {
            switch system?.colors[role] {
            case let prepared?: return prepared
            case nil: break
            }
            let color = unresolved(role)
            let requirement = standardScheme.requirement(for: role.schemeKey)
            let adjustsContrast = usesNativeColors || !overrides.isEmpty || !washOverrides.isEmpty || accentSource != .scheme || scopedAccent != nil
            return adjustsContrast
                ? requirement.map { requirement in
                    AdaptiveColor(
                        contrasting: color, opaque: usesNativeColors && overrides[role] == nil && role != .accent && (systemColors?.native[role] ?? role.native) != nil ? solved(role.schemeKey) : nil, on: Self.grounds.map(raw),
                        washes: InteractionWash.allCases.map { wash in self[wash] }, requirement: requirement, gamut: usesNativeColors ? .displayP3 : standardScheme.gamut,
                        increasedOnly: role == .accent)
                } ?? color : color
        }
        set { overrides[role] = newValue }
    }

    public subscript(wash: InteractionWash) -> AdaptiveColor {
        get {
            system?.washes[wash] ?? washOverrides[wash] ?? (wash == .selected ? overrides[.selection] : nil)
                ?? {
                    let customGrounds = usesNativeColors || Self.grounds.contains { overrides[$0] != nil }
                    let needsDynamicWash =
                        switch wash {
                        case .highlight, .selected: customGrounds || scopedAccent != nil || overrides[.accent] != nil || accentSource != .scheme
                        case .dangerSurface: customGrounds || overrides[.destructive] != nil
                        case .disabledSurface, .hover, .pressed: customGrounds || overrides[.primary] != nil
                        }
                    let ink: Role =
                        switch wash {
                        case .disabledSurface, .hover, .pressed: .primary
                        case .highlight, .selected: .accent
                        case .dangerSurface: .destructive
                        }
                    let distance = standardScheme.separation(role: wash.schemeKey, ground: .canvas) ?? standardScheme.distinction
                    return needsDynamicWash ? AdaptiveColor(washing: raw(ink), over: Self.grounds.map(raw), distance: distance) : solved(wash.schemeKey)
                }()
        }
        set { washOverrides[wash] = newValue }
    }

    private func raw(_ role: Role) -> AdaptiveColor {
        switch role {
        case .accent: scopedAccent ?? overrides[role] ?? configuredAccent ?? solved(role.schemeKey)
        default:
            overrides[role]
                ?? (usesNativeColors
                    ? (systemColors?.native[role] ?? role.native).map { preferred in
                        Self.grounds.dropFirst().firstIndex(of: role).map { index in
                            AdaptiveColor(elevating: preferred, above: raw(.canvas), toward: raw(.primary), distance: Double(index) * standardScheme.distinction)
                        } ?? preferred
                    } : nil) ?? solved(role.schemeKey)
        }
    }

    func unresolved(_ role: Role) -> AdaptiveColor { role == .selection ? overrides[role] ?? self[.selected] : raw(role) }

    private var configuredAccent: AdaptiveColor? {
        switch accentSource {
        case .system: systemColors?.native[.accent] ?? AdaptiveColor(.accentColor)
        case .scheme: nil
        case .fixed(let color): color
        }
    }

    private func solved(_ role: SchemeRoleKey) -> AdaptiveColor {
        AdaptiveColor(light: standardScheme.light[role], dark: standardScheme.dark[role], lightIncreasedContrast: highContrastScheme.light[role], darkIncreasedContrast: highContrastScheme.dark[role])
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
    public var selection: AdaptiveColor { self[.selection] }
    public var success: AdaptiveColor { self[.success] }
    public var warning: AdaptiveColor { self[.warning] }
    public var destructive: AdaptiveColor { self[.destructive] }
    public var info: AdaptiveColor { self[.info] }
    public var scrim: AdaptiveColor { self[.scrim] }
    public var shadow: AdaptiveColor { self[.shadow] }

    public var chartSeries: [AdaptiveColor] { chartOverride ?? solvedChartSeries }

    private var solvedChartSeries: [AdaptiveColor] {
        let high = Dictionary(uniqueKeysWithValues: zip(highContrastScheme.light.chartIndices, zip(highContrastScheme.light.chart, highContrastScheme.dark.chart)))
        return zip(standardScheme.light.chartIndices, zip(standardScheme.light.chart, standardScheme.dark.chart)).compactMap { id, pair in
            high[id].map { light, dark in AdaptiveColor(light: pair.0, dark: pair.1, lightIncreasedContrast: light, darkIncreasedContrast: dark) }
        }
    }

    // --- [RESOLUTION]

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> ResolvedPalette { resolved(in: AdaptiveColor.environment(for: colorScheme, contrast: contrast)) }

    public func resolved(in environment: EnvironmentValues) -> ResolvedPalette {
        let colors = Dictionary(uniqueKeysWithValues: Role.allCases.map { role in (role, self[role].color(in: environment)) })
        let washes = Dictionary(uniqueKeysWithValues: InteractionWash.allCases.map { wash in (wash, self[wash].color(in: environment)) })
        return ResolvedPalette(colors: colors, washes: washes, chartSeries: chartSeries.map { color in color.color(in: environment) })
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
