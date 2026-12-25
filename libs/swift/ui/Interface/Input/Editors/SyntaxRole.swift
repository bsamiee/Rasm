internal import Algorithms
internal import AppKit
public import Color
internal import Foundation
internal import SwiftUI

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SyntaxRole {
    public var token: ColorToken {
        let source: ColorToken.Source =
            switch self {
            case .plain, .variable: .role(.primary)
            case .operator, .punctuation: .role(.secondary)
            case .comment, .lineNumber: .role(.muted)
            case .function: .role(.accent)
            case .string: .role(.destructive)
            case .macro: .hue(35)
            case .attribute: .hue(55)
            case .type: .hue(195)
            case .number: .hue(255)
            case .keyword: .hue(305)
            }
        return ColorToken(name: "code.\(rawValue)", source: source, ground: .token(self == .lineNumber ? .codeGutter : .codeCanvas))
    }
}

extension ColorToken {
    public static let codeCanvas = Self(name: "code.canvas", source: .role(.canvas), requirement: nil)
    public static let codeGutter = Self(name: "code.gutter", source: .tint(.role(.primary), opacity: 0.03), ground: .token(.codeCanvas), requirement: nil)
    public static let currentLine = Self(name: "code.currentLine", source: .tint(.role(.accent), opacity: 0.08, increasedContrast: 0.14), ground: .token(.codeCanvas), requirement: nil)
    public static let insertionPoint = Self(name: "code.insertionPoint", source: .role(.accent), ground: .token(.codeCanvas), requirement: nil)
    public static let selection = Self(
        name: "code.selection", source: .native(SwiftUI.Color(nsColor: .selectedTextBackgroundColor), otherwise: .role(.selected)), ground: .token(.codeCanvas), requirement: nil)
    public static let findMatch = Self(name: "code.findMatch", source: .tint(found, opacity: 0.22, increasedContrast: 0.32), ground: .token(.codeCanvas), requirement: nil)
    public static let activeFindMatch = Self(name: "code.activeFindMatch", source: .tint(found, opacity: 0.36, increasedContrast: 0.46), ground: .token(.codeCanvas), requirement: nil)
    public static let addition = Self(name: "code.addition", source: .tint(.role(.success), opacity: 0.14, increasedContrast: 0.24), ground: .token(.codeCanvas), requirement: nil)
    public static let removal = Self(name: "code.removal", source: .tint(.role(.destructive), opacity: 0.14, increasedContrast: 0.24), ground: .token(.codeCanvas), requirement: nil)
    public static let modification = Self(name: "code.modification", source: .tint(.role(.info), opacity: 0.14, increasedContrast: 0.24), ground: .token(.codeCanvas), requirement: nil)
    public static let diagnosticError = Self(name: "code.diagnosticError", source: .role(.destructive), ground: .token(.codeCanvas), requirement: nil)
    public static let diagnosticWarning = Self(name: "code.diagnosticWarning", source: .role(.warning), ground: .token(.codeCanvas), requirement: nil)

    private static let found: Source = .native(SwiftUI.Color(nsColor: .findHighlightColor), otherwise: .role(.warning))

    public static let code: [Self] = {
        let marks: [Self] = [
            .codeCanvas, .codeGutter, .currentLine, .insertionPoint, .selection, .findMatch, .activeFindMatch, .addition, .removal, .modification, .diagnosticError, .diagnosticWarning
        ]
        return Array(chain(SyntaxRole.allCases.map(\.token), marks))
    }()
}

extension Palette {
    public subscript(role: SyntaxRole) -> AdaptiveColor {
        get { self[role.token] }
        set { self[role.token] = newValue }
    }
}

extension ResolvedPalette { public subscript(role: SyntaxRole) -> PerceptualColor { self[role.token] } }

extension [SyntaxRole: InlinePresentationIntent] {
    func apply(to line: NSMutableAttributedString, at range: NSRange, spans: [CodeSyntaxSpan], font: Font, in context: Font.Context) {
        let start = spans.partitioningIndex { span in span.range.upperBound > range.location }
        let shown = isEmpty ? [] : spans[start...].prefix { span in span.range.location < range.upperBound }
        let styled = shown.compactMap { span in self[span.role].map { intent in (range: NSIntersectionRange(range, span.range), font: font.formatted(intent).resolve(in: context).ctFont as NSFont) } }
        styled.forEach { entry in line.addAttribute(.font, value: entry.font, range: NSRange(location: entry.range.location - range.location, length: entry.range.length)) }
    }
}
