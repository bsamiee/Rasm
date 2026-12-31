public import AppKit
internal import CoreGraphics
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct EditorBehavior: Sendable {
    public var height = EditorHeight.fills
    public var overscroll: CGFloat = 0
    public var header = Visibility.hidden
    public var shortcuts: [KeyboardShortcut: CodeEditingCommand] = [
        KeyboardShortcut(.upArrow, modifiers: [.command, .control]): .moveLinesUp, KeyboardShortcut(.downArrow, modifiers: [.command, .control]): .moveLinesDown,
        KeyboardShortcut(.leftArrow, modifiers: [.command, .control]): .toggleFold, KeyboardShortcut("'"): .nextProblem, KeyboardShortcut("'", modifiers: [.command, .shift]): .previousProblem,
        KeyboardShortcut("\"", modifiers: [.command, .shift]): .previousProblem
    ]
    public var commandBarSurface: SurfaceStyle.Tier? = .control()
    public var tableSurface: SurfaceStyle.Tier? = .opaque()
    public var codeBlockHeader = Visibility.automatic
    public var codeBlockChrome = Visibility.automatic
    public var foldSymbol = "chevron.forward"
    public var assistance: Binding<TextAssistance>?
    public var completions: (triggers: Set<Character>, words: @MainActor (_ word: String, _ text: String, _ offset: Int) -> [String])?
    public var files: (@MainActor ([URL]) -> String?)?
    public var gutter: (@MainActor (_ line: Int) -> [CodeGutterMark])?
    public var diffMarkers: [Int: CodeDiffMarker] = [:]
    public var breakpoints: Binding<Set<Int>>?
    public var find: (query: Binding<FindQuery>, show: (@MainActor () -> Void)?)?
    public var onSelectionChange: (@MainActor (_ ranges: [NSRange], _ positions: [CodeLinePosition]) -> Void)?
    var onCommandKey: (@MainActor (Character) -> Bool)?

    public init() {}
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
    public var blockquoteBarWidth: CGFloat = 2

    public var textContainerInset: CGSize { CGSize(width: textContainerHorizontalInset, height: textContainerVerticalInset) }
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
