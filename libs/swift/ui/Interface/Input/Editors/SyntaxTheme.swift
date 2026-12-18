internal import Color
private import Containers
public import SwiftUI
private import Synchronization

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

struct ResolvedSyntaxTheme: Equatable, Sendable {
    let canvas: PerceptualColor
    let gutterBackground: PerceptualColor
    let gutterDivider: PerceptualColor
    fileprivate let foregrounds: [SyntaxRole: PerceptualColor]
    fileprivate let highlights: [SyntaxHighlight: PerceptualColor]

    subscript(role: SyntaxRole) -> PerceptualColor { foregrounds[role] ?? .clear }

    subscript(highlight: SyntaxHighlight) -> PerceptualColor { highlights[highlight] ?? .clear }
}

public struct SyntaxTheme: Hashable, Sendable {
    private struct CacheKey: Hashable, Sendable {
        let paletteRevision: UInt64
        let colorScheme: ColorScheme
        let contrast: ColorSchemeContrast
        let roleOverrides: [SyntaxRole: AdaptiveColor]
        let highlightOverrides: [SyntaxHighlight: AdaptiveColor]
    }

    private static let cache = Mutex(BoundedCache<CacheKey, ResolvedSyntaxTheme>(capacity: 32))

    public var roleOverrides: [SyntaxRole: AdaptiveColor]
    public var highlightOverrides: [SyntaxHighlight: AdaptiveColor]

    public init(roleOverrides: [SyntaxRole: AdaptiveColor] = [:], highlightOverrides: [SyntaxHighlight: AdaptiveColor] = [:]) {
        self.roleOverrides = roleOverrides
        self.highlightOverrides = highlightOverrides
    }

    func resolved(palette: Palette, colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> ResolvedSyntaxTheme {
        let base = palette.resolved(for: colorScheme, contrast: contrast)
        let key = CacheKey(paletteRevision: base.revision, colorScheme: colorScheme, contrast: contrast, roleOverrides: roleOverrides, highlightOverrides: highlightOverrides)
        return Self.cache.withLock { store in
            switch store.touch(key) {
            case let hit?: return hit
            case nil:
                let computed = computeResolved(base: base, palette: palette, colorScheme: colorScheme, contrast: contrast)
                store[key] = computed
                return computed
            }
        }
    }

    private func computeResolved(base: ResolvedPalette, palette: Palette, colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> ResolvedSyntaxTheme {
        let canvas = base[.canvas]
        let (lightness, chroma) = colorScheme == .dark ? (0.78, 0.16) : (0.44, 0.17)
        let (wash, lineWash) = contrast == .increased ? (0.24, 0.14) : (0.14, 0.08)
        let legible = { (color: PerceptualColor) in palette.foreground(color, on: canvas, contrast: contrast) }
        let hued = { (degrees: Double) in legible(PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: degrees).gamutMapped(to: .displayP3)) }
        let washed = { (role: Palette.Role, strength: Double) in base[role].withAlpha(strength).composited(over: canvas) }

        let foreground = { (role: SyntaxRole) -> PerceptualColor in
            switch role {
            case .plain, .variable: base[.primary]
            case .operator, .punctuation: base[.secondary]
            case .comment, .lineNumber: base[.muted]
            case .function: legible(base[.accent])
            case .string: legible(base[.destructive])
            case .macro: hued(35)
            case .attribute: hued(55)
            case .type: hued(195)
            case .number: hued(255)
            case .keyword: hued(305)
            }
        }
        let highlight = { (mark: SyntaxHighlight) -> PerceptualColor in
            switch mark {
            case .currentLine: washed(.accent, lineWash)
            case .selection: base[.selection]
            case .findMatch: washed(.warning, wash + 0.08)
            case .activeFindMatch: washed(.warning, wash + 0.22)
            case .addition: washed(.success, wash)
            case .removal: washed(.destructive, wash)
            case .modification: washed(.info, wash)
            case .diagnosticError: base[.destructive]
            case .diagnosticWarning: base[.warning]
            }
        }

        return ResolvedSyntaxTheme(
            canvas: canvas, gutterBackground: base[.surface], gutterDivider: base[.borderSubtle],
            foregrounds: Dictionary(
                uniqueKeysWithValues: SyntaxRole.allCases.map { role in (role, roleOverrides[role].map { color in legible(color.color(for: colorScheme, contrast: contrast)) } ?? foreground(role)) }),
            highlights: Dictionary(uniqueKeysWithValues: SyntaxHighlight.allCases.map { mark in (mark, highlightOverrides[mark]?.color(for: colorScheme, contrast: contrast) ?? highlight(mark)) }))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var syntaxTheme = SyntaxTheme() }
