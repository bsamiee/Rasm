public import AppKit
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct EditorBehavior: Sendable {
    public var height: EditorHeight = .fills
    public var overscroll: CGFloat = 0
    public var highlightCacheCapacity: Int? = 16
    public var markdownCache: MarkdownCache = .shared
    public var header: Visibility = .hidden
    public var shortcuts: [KeyboardShortcut: CodeEditingCommand] = [
        KeyboardShortcut(.upArrow, modifiers: [.command, .control]): .moveLinesUp, KeyboardShortcut(.downArrow, modifiers: [.command, .control]): .moveLinesDown,
        KeyboardShortcut(.leftArrow, modifiers: [.command, .control]): .toggleFold, KeyboardShortcut("'"): .nextProblem, KeyboardShortcut("'", modifiers: [.command, .shift]): .previousProblem,
        KeyboardShortcut("\"", modifiers: [.command, .shift]): .previousProblem
    ]
    public var formattingShortcuts: [RichTextCommand: KeyboardShortcut] = [.bold: KeyboardShortcut("b"), .italic: KeyboardShortcut("i"), .underline: KeyboardShortcut("u")]
    public var commandBarSurface: SurfaceStyle.Tier? = .control()
    public var tableSurface: SurfaceStyle.Tier? = .opaque()
    public var codeBlockHeader: Visibility = .automatic
    public var codeBlockChrome: Visibility = .automatic
    public var foldSymbol = "chevron.forward"
    public var assistance: Binding<TextAssistance>?
    public var completions: (triggers: Set<Character>, words: @MainActor (_ word: String, _ text: String, _ offset: Int) -> [String])?
    public var files: (@MainActor ([URL]) -> String?)?
    public var gutter: (@MainActor (_ line: Int) -> [CodeGutterMark])?
    public var rotors: [Rotor] = Rotor.allCases
    public var diffMarkers: [Int: CodeDiffMarker] = [:]
    public var breakpoints: Binding<Set<Int>>?
    public var find: (query: Binding<FindQuery>, show: (@MainActor () -> Void)?)?
    public var onSelectionChange: (@MainActor (_ ranges: [NSRange], _ positions: [CodeLinePosition]) -> Void)?
    @Init(.ignore) var onCommandKey: (@MainActor (KeyboardShortcut) -> Bool)?
}

public enum EditorHeight: Hashable, Sendable {
    case fills
    case fits(ClosedRange<CGFloat>)
}

@MemberwiseInit(.public) public struct EditorMetrics: Hashable, Sendable {
    public static let standard = Self()

    public var richTextMinimumHeight: CGFloat = 100
    public var richTextFloorHeight: CGFloat = 48
    public var commandButtonWidth: CGFloat = 22
    public var commandButtonHeight: CGFloat = 20
    public var textContainerHorizontalInset: CGFloat = 4
    public var textContainerVerticalInset: CGFloat = 6
    public var gutterMinimumWidth: CGFloat = 30
    public var gutterHorizontalPadding: CGFloat = 12
    public var gutterDiffMarkerWidth: CGFloat = 2
    public var gutterBreakpointDiameter: CGFloat = 6
    public var gutterDiagnosticSize: CGFloat = 10
    public var diagnosticMarks: [CodeDiagnostic.Severity: CodeGutterMark.Shape] = [
        .note: .symbol("info.circle.fill"), .warning: .symbol("exclamationmark.triangle.fill"), .error: .symbol("xmark.octagon.fill")
    ]
    public var diagnosticUnderline: NSUnderlineStyle = [.thick, .patternDot]
    public var blockquoteBarWidth: CGFloat = 2
    public var headingRoles: [Typography.Role] = [.title, .title2, .title3, .headline]

    public var textContainerInset: CGSize { CGSize(width: textContainerHorizontalInset, height: textContainerVerticalInset) }

    func heading(_ level: Int) -> Typography.Role { headingRoles.dropFirst(max(1, level) - 1).first ?? headingRoles.last ?? .body }
}

@MemberwiseInit(.public) public struct TextAssistance: Hashable, Sendable {
    public static let prose = Self(substitutesQuotes: false, substitutesDashes: false)

    public static let source = Self(
        correctsSpelling: false, replacesText: false, substitutesQuotes: false, substitutesDashes: false, checksSpelling: false, checksGrammar: false, completes: false, spacesPastedWords: false,
        writingTools: .none, rewritesAsPlainText: true)

    public var correctsSpelling = true
    public var replacesText = true
    public var substitutesQuotes = true
    public var substitutesDashes = true
    public var checksSpelling = true
    public var checksGrammar = true
    public var completes = true
    public var spacesPastedWords = true
    public var detectsLinks = false
    public var detectsData = false
    public var writingTools: NSWritingToolsBehavior = .default
    public var rewritesAsPlainText = false
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var editorBehavior = EditorBehavior()
    @Entry public var editorMetrics: EditorMetrics = .standard
}
