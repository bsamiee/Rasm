internal import Algorithms
internal import AppKit
internal import Color
private import Containers
public import Foundation
internal import MemberwiseInit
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
    case insertionPoint
    case selection
    case findMatch
    case activeFindMatch
    case addition
    case removal
    case modification
    case diagnosticError
    case diagnosticWarning
}

struct ResolvedSyntaxTheme: Equatable, Sendable {
    let canvas: PerceptualColor
    let gutterBackground: PerceptualColor
    let gutterDivider: PerceptualColor
    let traits: [SyntaxRole: InlinePresentationIntent]
    fileprivate let foregrounds: [SyntaxRole: PerceptualColor]
    fileprivate let highlights: [SyntaxHighlight: PerceptualColor]

    subscript(role: SyntaxRole) -> PerceptualColor { foregrounds[role] ?? .clear }

    subscript(highlight: SyntaxHighlight) -> PerceptualColor { highlights[highlight] ?? .clear }
}

@MemberwiseInit(.public) public struct SyntaxTheme: Hashable, Sendable {
    private struct CacheKey: Hashable, Sendable {
        let paletteRevision: UInt64
        let colorScheme: ColorScheme
        let contrast: ColorSchemeContrast
        let theme: SyntaxTheme
    }

    private static let cache = Mutex(BoundedCache<CacheKey, ResolvedSyntaxTheme>(capacity: 32))

    public var roleOverrides: [SyntaxRole: AdaptiveColor] = [:]
    public var highlightOverrides: [SyntaxHighlight: AdaptiveColor] = [:]
    public var traits: [SyntaxRole: InlinePresentationIntent] = [:]
    public var canvas: AdaptiveColor? = nil

    func resolved(palette: Palette, colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> ResolvedSyntaxTheme {
        let base = palette.resolved(for: colorScheme, contrast: contrast)
        let key = CacheKey(paletteRevision: base.revision, colorScheme: colorScheme, contrast: contrast, theme: self)
        return Self.cache.withLock { store in store.value(forKey: key) { computeResolved(base: base, palette: palette, colorScheme: colorScheme, contrast: contrast) } }
    }

    private func computeResolved(base: ResolvedPalette, palette: Palette, colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> ResolvedSyntaxTheme {
        let ground = self.canvas.map { color in color.color(for: colorScheme, contrast: contrast).withAlpha(1) }
        let canvas = ground ?? base[.canvas]
        let appearance = palette.usesNativeColors ? NSAppearance.resolved(for: colorScheme, contrast: contrast) : nil
        let native = { (color: NSColor) in appearance.flatMap { appearance in color.resolvedPerceptualColor(in: appearance) } }
        let found = native(.findHighlightColor) ?? base[.warning]
        let (lightness, chroma) = ColorScheme(on: canvas) == .dark ? (0.78, 0.16) : (0.44, 0.17)
        let (wash, lineWash) = contrast == .increased ? (0.24, 0.14) : (0.14, 0.08)
        let legible = { (color: PerceptualColor) in palette.foreground(color, on: canvas, contrast: contrast) }
        let hued = { (degrees: Double) in legible(PerceptualColor(oklch: .init(lightness: lightness, chroma: chroma, hue: degrees)).gamutMapped(to: .displayP3)) }
        let inked = { (role: SolvedColorScheme.Role) in ground == nil ? base[role] : legible(base[role]) }
        let washed = { (color: PerceptualColor, strength: Double) in color.withAlpha(strength).composited(over: canvas) }

        let foreground = { (role: SyntaxRole) -> PerceptualColor in
            switch role {
            case .plain, .variable: inked(.primary)
            case .operator, .punctuation: inked(.secondary)
            case .comment, .lineNumber: inked(.muted)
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
            case .currentLine: washed(base[.accent], lineWash)
            case .insertionPoint: base[.accent]
            case .selection: native(.selectedTextBackgroundColor) ?? (ground == nil ? base[.selected] : washed(base[.accent], wash + 0.16))
            case .findMatch: washed(found, wash + 0.08)
            case .activeFindMatch: washed(found, wash + 0.22)
            case .addition: washed(base[.success], wash)
            case .removal: washed(base[.destructive], wash)
            case .modification: washed(base[.info], wash)
            case .diagnosticError: base[.destructive]
            case .diagnosticWarning: base[.warning]
            }
        }

        return ResolvedSyntaxTheme(
            canvas: canvas, gutterBackground: ground ?? base[.surface], gutterDivider: base[.borderSubtle], traits: traits,
            foregrounds: Dictionary(
                uniqueKeysWithValues: SyntaxRole.allCases.map { role in (role, roleOverrides[role].map { color in legible(color.color(for: colorScheme, contrast: contrast)) } ?? foreground(role)) }),
            highlights: Dictionary(uniqueKeysWithValues: SyntaxHighlight.allCases.map { mark in (mark, highlightOverrides[mark]?.color(for: colorScheme, contrast: contrast) ?? highlight(mark)) }))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var syntaxTheme = SyntaxTheme() }

extension ResolvedSyntaxTheme {
    func applyTraits(to line: NSMutableAttributedString, at range: NSRange, spans: [CodeSyntaxSpan], font: Font, in context: Font.Context) {
        let start = spans.partitioningIndex { span in span.range.upperBound > range.location }
        let shown = traits.isEmpty ? [] : spans[start...].prefix { span in span.range.location < range.upperBound }
        let styled = shown.compactMap { span in traits[span.role].map { intent in (range: NSIntersectionRange(range, span.range), font: font.formatted(intent).resolve(in: context).ctFont as NSFont) }
        }
        styled.forEach { entry in line.addAttribute(.font, value: entry.font, range: NSRange(location: entry.range.location - range.location, length: entry.range.length)) }
    }
}
