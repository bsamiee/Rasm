public import AppKit
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct EditorBehavior: Sendable {
    public var height = EditorHeight.fills
    public var overscroll: CGFloat = 0
    public var header = Visibility.hidden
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

extension EnvironmentValues { @Entry public var editorBehavior = EditorBehavior() }
