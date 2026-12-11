public import Color
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct AdaptiveColor: ShapeStyle, Hashable, Sendable {
    public let light: PerceptualColor
    public let dark: PerceptualColor
    public let lightIncreasedContrast: PerceptualColor
    public let darkIncreasedContrast: PerceptualColor

    public init(
        light: PerceptualColor,
        dark: PerceptualColor,
        lightIncreasedContrast: PerceptualColor? = nil,
        darkIncreasedContrast: PerceptualColor? = nil,
    ) {
        self.light = light
        self.dark = dark
        self.lightIncreasedContrast = lightIncreasedContrast ?? light
        self.darkIncreasedContrast = darkIncreasedContrast ?? dark
    }

    public init(uniform: PerceptualColor) {
        self.init(light: uniform, dark: uniform, lightIncreasedContrast: uniform, darkIncreasedContrast: uniform)
    }

    public func color(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> PerceptualColor {
        switch (colorScheme, contrast) {
            case (.light, .increased): lightIncreasedContrast
            case (.dark, .increased): darkIncreasedContrast
            case (.dark, _): dark
            case (.light, _): light
            @unknown default: light
        }
    }

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> SwiftUI.Color.Resolved {
        color(for: colorScheme, contrast: contrast).resolved
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.Resolved {
        resolved(for: environment.colorScheme, contrast: environment.colorSchemeContrast)
    }

    public var swiftUIColor: SwiftUI.Color {
        SwiftUI.Color(self)
    }
}

public struct SolvedForeground: ShapeStyle, Hashable, Sendable {
    public let preferred: AdaptiveColor
    public let background: AdaptiveColor
    public let requirement: ContrastRequirement

    public init(
        _ preferred: AdaptiveColor,
        on background: AdaptiveColor,
        requirement: ContrastRequirement = .text,
    ) {
        self.preferred = preferred
        self.background = background
        self.requirement = requirement
    }

    public func resolve(in environment: EnvironmentValues) -> SwiftUI.Color.Resolved {
        let scheme = environment.colorScheme
        let contrast = environment.colorSchemeContrast
        let fg = preferred.color(for: scheme, contrast: contrast)
        let bg = background.color(for: scheme, contrast: contrast)
        return fg.composited(over: bg).withContrast(against: [bg], requirement: requirement.promoted(for: SchemeContrast(contrast))).resolved
    }
}

public struct ResolvedPalette: Equatable, Hashable, Sendable {
    public let colors: [Palette.Role: PerceptualColor]
    public let washes: [Palette.InteractionWash: PerceptualColor]
    public let chartSeries: [PerceptualColor]

    public subscript(role: Palette.Role) -> PerceptualColor {
        colors[role] ?? .clear
    }

    public subscript(wash: Palette.InteractionWash) -> PerceptualColor {
        washes[wash] ?? .clear
    }
}

public struct Palette: Equatable, Hashable, Sendable {
    // --- [ROLES]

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
    }

    // --- [STORAGE]

    public static let `default`: Self = {
        let standard = SolvedColorScheme.default
        do {
            let high = try SolvedColorScheme.solve(
                seeds: standard.seeds,
                variant: standard.variant,
                contrast: .high,
                distinction: standard.distinction,
                gamut: standard.gamut,
            )
            return Self(standardScheme: standard, highContrastScheme: high)
        } catch {
            preconditionFailure("Default high contrast scheme failed verification: \(error)")
        }
    }()

    public let standardScheme: SolvedColorScheme
    public let highContrastScheme: SolvedColorScheme
    public var overrides: [Role: AdaptiveColor]

    public init(
        standardScheme: SolvedColorScheme,
        highContrastScheme: SolvedColorScheme,
        overrides: [Role: AdaptiveColor] = [:],
    ) {
        self.standardScheme = standardScheme
        self.highContrastScheme = highContrastScheme
        self.overrides = overrides
    }

    public init(
        seeds: SchemeSeeds,
        variant: SchemeVariant = .fidelity,
        gamut: ColorGamut = .displayP3,
    ) throws(ColorError) {
        let standard = try SolvedColorScheme.solve(seeds: seeds, variant: variant, contrast: .standard, gamut: gamut)
        let high = try SolvedColorScheme.solve(seeds: seeds, variant: variant, contrast: .high, gamut: gamut)
        self.init(standardScheme: standard, highContrastScheme: high)
    }

    // --- [TOKENS]

    public subscript(role: Role) -> AdaptiveColor {
        get {
            overrides[role]
                ?? AdaptiveColor(
                    light: standardScheme.light[role.schemeKey],
                    dark: standardScheme.dark[role.schemeKey],
                    lightIncreasedContrast: highContrastScheme.light[role.schemeKey],
                    darkIncreasedContrast: highContrastScheme.dark[role.schemeKey],
                )
        }
        set { overrides[role] = newValue }
    }

    public subscript(wash: InteractionWash) -> AdaptiveColor {
        AdaptiveColor(
            light: standardScheme.light[wash.schemeKey],
            dark: standardScheme.dark[wash.schemeKey],
            lightIncreasedContrast: highContrastScheme.light[wash.schemeKey],
            darkIncreasedContrast: highContrastScheme.dark[wash.schemeKey],
        )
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

    public var accentOverride: AdaptiveColor? {
        get { overrides[.accent] }
        set { overrides[.accent] = newValue }
    }

    public var chartSeries: [AdaptiveColor] {
        let count = min(standardScheme.light.chart.count, standardScheme.dark.chart.count)
        return (0..<count).map { idx in
            AdaptiveColor(
                light: standardScheme.light.chart[idx],
                dark: standardScheme.dark.chart[idx],
                lightIncreasedContrast: highContrastScheme.light.chart.indices.contains(idx) ? highContrastScheme.light.chart[idx] : standardScheme.light.chart[idx],
                darkIncreasedContrast: highContrastScheme.dark.chart.indices.contains(idx) ? highContrastScheme.dark.chart[idx] : standardScheme.dark.chart[idx],
            )
        }
    }

    // --- [RESOLUTION]

    public func resolved(for colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> ResolvedPalette {
        let scheme = contrast == .increased ? highContrastScheme : standardScheme
        let modeRoles = scheme.roles(for: colorScheme == .dark ? .dark : .light)
        let colors = Dictionary(
            uniqueKeysWithValues: Role.allCases.map { role in
                (role, overrides[role]?.color(for: colorScheme, contrast: contrast) ?? modeRoles[role.schemeKey])
            }
        )
        let washes = Dictionary(
            uniqueKeysWithValues: InteractionWash.allCases.map { wash in
                (wash, modeRoles[wash.schemeKey])
            }
        )
        return ResolvedPalette(colors: colors, washes: washes, chartSeries: modeRoles.chart)
    }

    public func foreground(
        _ preferred: AdaptiveColor,
        on background: AdaptiveColor,
        requirement: ContrastRequirement = .text,
    ) -> SolvedForeground {
        SolvedForeground(preferred, on: background, requirement: requirement)
    }

    public func foreground(
        _ preferred: PerceptualColor,
        on background: PerceptualColor,
        requirement: ContrastRequirement = .text,
        contrast: ColorSchemeContrast = .standard,
    ) -> PerceptualColor {
        let opaqueGround = background.withAlpha(1.0)
        return preferred.composited(over: opaqueGround).withContrast(against: [opaqueGround], requirement: requirement.promoted(for: SchemeContrast(contrast)))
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
    public init(resolved: SwiftUI.Color.Resolved) {
        self.init(
            gamut: .sRGB,
            linear: SIMD3(Double(resolved.linearRed), Double(resolved.linearGreen), Double(resolved.linearBlue)),
            alpha: Double(resolved.opacity),
        )
    }

    public var resolved: SwiftUI.Color.Resolved {
        let rgb = linear(.sRGB)
        return SwiftUI.Color.Resolved(
            colorSpace: .sRGBLinear,
            red: Float(rgb.x),
            green: Float(rgb.y),
            blue: Float(rgb.z),
            opacity: Float(alpha),
        )
    }

    public var swiftUIColor: SwiftUI.Color {
        SwiftUI.Color(resolved)
    }
}

extension ColorGradient {
    public func sampledStops(subdivisionsPerSegment: Int = 8) -> [SwiftUI.Gradient.Stop] {
        sampledColors(subdivisionsPerSegment: subdivisionsPerSegment).map { sample in
            SwiftUI.Gradient.Stop(color: sample.color.swiftUIColor, location: CGFloat(sample.location))
        }
    }

    public func shapeStyle(subdivisionsPerSegment: Int = 8) -> AnyShapeStyle {
        let swiftUIGradient = SwiftUI.Gradient(stops: sampledStops(subdivisionsPerSegment: subdivisionsPerSegment))
        switch geometry {
            case .linear(let angleDegrees):
                let radians = (90.0 - angleDegrees) * .pi / 180.0
                let dx = 0.5 * cos(radians)
                let dy = 0.5 * sin(radians)
                return AnyShapeStyle(
                    LinearGradient(
                        gradient: swiftUIGradient,
                        startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 + dy),
                        endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 - dy),
                    )
                )
            case .radial(let center, let startRatio, let endRatio):
                return AnyShapeStyle(
                    RadialGradient(
                        gradient: swiftUIGradient,
                        center: UnitPoint(x: center.x, y: center.y),
                        startRadius: CGFloat(max(0.0, startRatio) * 100.0),
                        endRadius: CGFloat(max(startRatio, endRatio) * 100.0),
                    )
                )
            case .angular(let center, let angleDegrees):
                return AnyShapeStyle(
                    AngularGradient(
                        gradient: swiftUIGradient,
                        center: UnitPoint(x: center.x, y: center.y),
                        angle: .degrees(angleDegrees),
                    )
                )
            case .mesh(let grid):
                let positions = grid.points.map { point in SIMD2(Float(point.position.x), Float(point.position.y)) }
                let colors = grid.points.map(\.color.swiftUIColor)
                return AnyShapeStyle(MeshGradient(width: grid.columns, height: grid.rows, points: positions, colors: colors))
        }
    }
}
