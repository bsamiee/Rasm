public import Appearance
public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SyntaxRole: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case plain
    case keyword
    case type
    case function
    case variable
    case string
    case number
    case comment
    case `operator`
    case punctuation
    case attribute
    case macro
    case lineNumber
}

public enum SyntaxHighlight: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case currentLine
    case selection
    case findMatch
    case activeFindMatch
    case addition
    case removal
    case modification
    case diagnosticError
    case diagnosticWarning
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ResolvedSyntaxTheme: Equatable, Hashable, Sendable {
    public let canvas: PerceptualColor
    public let gutterBackground: PerceptualColor
    public let gutterDivider: PerceptualColor
    fileprivate let plain: PerceptualColor
    public let foregrounds: [SyntaxRole: PerceptualColor]
    public let highlights: [SyntaxHighlight: PerceptualColor]

    public subscript(role: SyntaxRole) -> PerceptualColor {
        foregrounds[role] ?? plain
    }

    public subscript(highlight: SyntaxHighlight) -> PerceptualColor {
        highlights[highlight] ?? .clear
    }
}

public struct SyntaxTheme: Equatable, Hashable, Sendable {
    public static let `default` = Self()

    public var roleOverrides: [SyntaxRole: AdaptiveColor]
    public var highlightOverrides: [SyntaxHighlight: AdaptiveColor]

    public init(
        roleOverrides: [SyntaxRole: AdaptiveColor] = [:],
        highlightOverrides: [SyntaxHighlight: AdaptiveColor] = [:],
    ) {
        self.roleOverrides = roleOverrides
        self.highlightOverrides = highlightOverrides
    }

    public func resolved(
        palette: Palette,
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
    ) -> ResolvedSyntaxTheme {
        let base = palette.resolved(for: colorScheme, contrast: contrast)
        let canvas = base[.canvas]
        let isDark = colorScheme == .dark
        let lightness = isDark ? 0.78 : 0.44
        let chroma = isDark ? 0.16 : 0.17

        func derivedHue(_ degrees: Double) -> PerceptualColor {
            let seed = PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: degrees).gamutMapped(to: .displayP3)
            return palette.foreground(seed, on: canvas, requirement: .text, contrast: contrast)
        }

        let defaultForegrounds: [SyntaxRole: PerceptualColor] = [
            .plain: base[.primary],
            .variable: base[.primary],
            .keyword: derivedHue(305),
            .type: derivedHue(195),
            .function: palette.foreground(base[.accent], on: canvas, requirement: .text, contrast: contrast),
            .string: palette.foreground(base[.destructive], on: canvas, requirement: .text, contrast: contrast),
            .number: derivedHue(255),
            .comment: base[.muted],
            .operator: base[.secondary],
            .punctuation: base[.secondary],
            .attribute: derivedHue(55),
            .macro: derivedHue(35),
            .lineNumber: base[.muted],
        ]

        let foregrounds = Dictionary(
            uniqueKeysWithValues: SyntaxRole.allCases.map { role in
                let chosen =
                    roleOverrides[role].map { override in
                        palette.foreground(override.color(for: colorScheme, contrast: contrast), on: canvas, requirement: .text, contrast: contrast)
                    }
                    ?? defaultForegrounds[role]
                    ?? base[.primary]
                return (role, chosen)
            }
        )

        let washStrength = contrast == .increased ? 0.24 : 0.14
        let defaultHighlights: [SyntaxHighlight: PerceptualColor] = [
            .currentLine: base[.accent].withAlpha(contrast == .increased ? 0.14 : 0.08).composited(over: canvas),
            .selection: base[.selection],
            .findMatch: base[.warning].withAlpha(washStrength + 0.08).composited(over: canvas),
            .activeFindMatch: base[.warning].withAlpha(washStrength + 0.22).composited(over: canvas),
            .addition: base[.success].withAlpha(washStrength).composited(over: canvas),
            .removal: base[.destructive].withAlpha(washStrength).composited(over: canvas),
            .modification: base[.info].withAlpha(washStrength).composited(over: canvas),
            .diagnosticError: base[.destructive],
            .diagnosticWarning: base[.warning],
        ]

        let highlights = Dictionary(
            uniqueKeysWithValues: SyntaxHighlight.allCases.map { mark in
                let chosen = highlightOverrides[mark]?.color(for: colorScheme, contrast: contrast) ?? defaultHighlights[mark] ?? .clear
                return (mark, chosen)
            }
        )

        return ResolvedSyntaxTheme(
            canvas: canvas,
            gutterBackground: base[.surface],
            gutterDivider: base[.borderSubtle],
            plain: foregrounds[.plain] ?? base[.primary],
            foregrounds: foregrounds,
            highlights: highlights,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var syntaxTheme: SyntaxTheme = .default
}

extension View {
    public func syntaxTheme(_ theme: SyntaxTheme) -> some View {
        environment(\.syntaxTheme, theme)
    }
}
