public import AppKit
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

public enum EditorHeight: Hashable, Sendable {
    case fills
    case fits(ClosedRange<CGFloat>)
}

struct EditorBehavior: Sendable {
    var height = EditorHeight.fills
    var overscroll: CGFloat = 0
    var assistance: Binding<TextAssistance>?
    var completionTriggers: Set<Character> = []
    var completions: (@MainActor (_ word: String, _ text: String, _ offset: Int) -> [String])?
    var files: (@MainActor ([URL]) -> String?)?
    var gutter: (@MainActor (_ line: Int) -> [CodeGutterMark])?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var editorBehavior = EditorBehavior() }

extension View {
    public func editorHeight(_ height: EditorHeight) -> some View { transformEnvironment(\.editorBehavior) { behavior in behavior.height = height } }

    public func editorOverscroll(_ share: CGFloat) -> some View { transformEnvironment(\.editorBehavior) { behavior in behavior.overscroll = share } }

    public func editorAssistance(_ assistance: Binding<TextAssistance>) -> some View { transformEnvironment(\.editorBehavior) { behavior in behavior.assistance = assistance } }

    public func editorCompletions(after triggers: Set<Character> = [], _ words: @escaping @MainActor (_ word: String, _ text: String, _ offset: Int) -> [String]) -> some View {
        transformEnvironment(\.editorBehavior) { behavior in (behavior.completionTriggers, behavior.completions) = (triggers, words) }
    }

    public func editorGutter(_ marks: @escaping @MainActor (_ line: Int) -> [CodeGutterMark]) -> some View { transformEnvironment(\.editorBehavior) { behavior in behavior.gutter = marks } }

    public func editorFiles(_ text: @escaping @MainActor ([URL]) -> String?) -> some View { transformEnvironment(\.editorBehavior) { behavior in behavior.files = text } }
}
