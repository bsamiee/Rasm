internal import Algorithms
internal import AppKit
private import Concurrency
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MarkdownMarks: Hashable, Sendable {
    case shown
    case dimmed
    case hidden
}

extension MarkdownMarks {
    static func ranges(in line: String, at location: Int, runs: some Collection<MarkdownSourceRendering.Run>) -> RangeSet<Int> {
        let end = location + line.trimmingSuffix(while: \.isNewline).utf16.count
        let start = min(end, location + (MarkdownLineOpening(line[...])?.length ?? 0))
        let covered = RangeSet(runs.map { run in run.range.lowerBound..<run.range.upperBound })
        let gaps = runs.isEmpty || runs.contains(where: \.isCell) ? RangeSet() : RangeSet(start..<end).subtracting(covered)
        let source = line as NSString
        return RangeSet(
            gaps.ranges.filter { gap in
                let text = source.substring(with: NSRange(gap).shifted(by: -location)).trimmingCharacters(in: .whitespaces)
                let link = text.hasPrefix("]") && runs.contains { run in run.range.upperBound == gap.lowerBound && run.target != nil }
                return !text.isEmpty && (link || text.allSatisfy { character in "*_~#[]!^\u{60}\\".contains(character) })
            })
    }

    func apply(to line: NSMutableAttributedString, at range: NSRange, runs: some Collection<MarkdownSourceRendering.Run>, isRevealed: Bool, dimmed: NSColor) {
        let marks = self == .shown ? RangeSet() : Self.ranges(in: line.string, at: range.location, runs: runs)
        marks.ranges.forEach { mark in
            let local = NSRange(mark).shifted(by: -range.location)
            switch self {
            case .hidden where !isRevealed: line.replaceCharacters(in: local, with: String(repeating: "\u{200B}", count: mark.count))
            case .dimmed, .hidden: line.addAttribute(.foregroundColor, value: dimmed, range: local)
            case .shown: ()
            }
        }
    }
}

public struct MarkdownEditingConfiguration: Sendable {
    public enum Link: Hashable, Sendable {
        case document(URL)
        case media(URL)

        public var url: URL {
            switch self {
            case .document(let url), .media(let url): url
            }
        }
    }

    public static let standard = Self()

    let id = CodeHighlighter.ID()
    let parse: @Sendable (String) -> AttributedString
    let directiveRole: @Sendable (AttributeContainer) -> SyntaxRole?
    let highlight: CodeHighlighter?
    let editor: CodeEditorConfiguration
    let marks: MarkdownMarks
    let open: (@MainActor @Sendable (Link) -> Bool)?

    public init<Scope: AttributeScope>(
        directives: Scope.Type = AttributeScopes.FoundationAttributes.self, allowsExtendedAttributes: Bool? = nil, baseURL: URL? = nil, highlight: CodeHighlighter? = .standard,
        editor: CodeEditorConfiguration = .init(showsLineNumbers: false, wrapsLines: true, highlightsCurrentLine: false, assistance: .prose), marks: MarkdownMarks = .shown,
        role: @escaping @Sendable (AttributeContainer) -> SyntaxRole? = { _ in nil }, open: (@MainActor @Sendable (Link) -> Bool)? = nil
    ) {
        let extends = allowsExtendedAttributes ?? (Scope.self != AttributeScopes.FoundationAttributes.self)
        parse = { source in AttributedString.markdown(source, including: directives, allowsExtendedAttributes: extends, baseURL: baseURL) }
        directiveRole = role
        self.highlight = highlight
        self.editor = editor
        self.marks = marks
        self.open = open
    }
}

public struct MarkdownEditor: View {
    private let title: LocalizedStringResource
    private let session: EditorSession
    private let configuration: MarkdownEditingConfiguration
    private let prompt: LocalizedStringResource?
    private let formattingBar: Visibility
    private let commands: [RichTextCommand]

    @FocusState private var isEditorFocused: Bool

    @State private var formatting = MarkdownFormatting()

    public init(
        _ title: LocalizedStringResource, session: EditorSession, configuration: MarkdownEditingConfiguration = .standard, prompt: LocalizedStringResource? = nil,
        formattingBar: Visibility = .automatic, commands: [RichTextCommand] = RichTextCommand.markdown
    ) {
        self.title = title
        self.session = session
        self.configuration = configuration
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = Array(commands.filter(RichTextCommand.markdown.contains).uniqued())
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RichTextCommandBar(commands: commands, visibility: formattingBar, isEditorFocused: isEditorFocused) {
                formatting.active(commands, in: session, configuration: configuration)
            } apply: { command in
                formatting.apply(command, to: session, configuration: configuration)
            }.disabled(!configuration.editor.isEditable || session.document.hasActiveInput)
            EditorView(title: title, session: session, mode: .markdown(configuration), configuration: configuration.editor, prompt: prompt).focused($isEditorFocused).environment(
                \.editorBehavior.onCommandKey, formattingBar == .hidden && configuration.editor.isEditable ? receive : nil)
        }.windowFocusScope()
    }

    private func receive(_ key: Character) -> Bool {
        commands.first { command in command.shortcut?.key.character == key }.map { command in formatting.apply(command, to: session, configuration: configuration) } != nil
    }
}

struct MarkdownSourceRendering: Sendable {
    struct Run: Hashable, Sendable {
        var range: NSRange
        let intent: InlinePresentationIntent
        let level: Int?
        let target: MarkdownEditingConfiguration.Link?
        let role: SyntaxRole?
        let isCell: Bool
    }

    var runs: [Run]
    var spans: [CodeSyntaxSpan]

    @concurrent static func render(_ source: String, configuration: MarkdownEditingConfiguration, reusing known: [MarkdownBlock: Self] = [:]) async -> (whole: Self, blocks: [MarkdownBlock: Self]) {
        let (pieces, blocks) = await MarkdownBlock.rendered(source, reusing: known) { block in await render(block, configuration: configuration) }
        let placed = pieces.map { offset, rendering in rendering.moved { range in range.shifted(by: offset) } }
        return (Self(runs: placed.flatMap(\.runs), spans: placed.flatMap(\.spans)), blocks)
    }

    @concurrent private static func render(_ block: MarkdownBlock, configuration: MarkdownEditingConfiguration) async -> Self {
        let source = block.source
        let parsed = configuration.parse(source)
        let placed = parsed.sourceRuns(in: source).filter { entry in entry.range.upperBound <= block.utf16Length }
        let runs = placed.map { run, range, isExact in
            let kinds = run.presentationIntent?.components.map(\.kind) ?? []
            let target = run.imageURL.map(MarkdownEditingConfiguration.Link.media) ?? run.link.map(MarkdownEditingConfiguration.Link.document)
            let intent: InlinePresentationIntent = kinds.contains { kind in kind.isCodeBlock } ? .code : run.inlinePresentationIntent ?? []
            return Run(
                range: range, intent: isExact ? intent : [], level: kinds.lazy.compactMap(\.headingLevel).first, target: isExact ? target : nil,
                role: isExact ? configuration.directiveRole(run.attributes) : nil, isCell: kinds.contains { kind in kind.tableColumn != nil })
        }
        let code = placed.compactMap { run, range, _ -> (language: String?, text: String, range: NSRange)? in
            switch run.presentationIntent?.components.first?.kind {
            case .codeBlock(let language)?: (language, String(parsed[run.range].characters), range)
            default: nil
            }
        }
        let spans = await code.concurrentMap { block in await configuration.highlight?.spans(of: block.text, language: block.language, at: block.range, in: source) ?? [] }.flatMap(\.self)
        return Self(runs: runs, spans: spans.isEmpty ? [] : CodeSyntaxSnapshot(source: source, spans: spans).renderingSpans)
    }

    func following(_ edit: EditorSourceEdit, documentLength: Int) -> Self { moved { range in edit.following(range, documentLength: documentLength) } }

    private func moved(_ move: (NSRange) -> NSRange?) -> Self {
        let movedRuns = runs.compactMap { run in
            move(run.range).map { range in
                var next = run
                next.range = range
                return next
            }
        }
        return Self(runs: movedRuns, spans: spans.compactMap { span in move(span.range).map { range in CodeSyntaxSpan(range: range, role: span.role) } })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeHighlighter {
    fileprivate func spans(of code: String, language: String?, at range: NSRange, in source: String) async -> [CodeSyntaxSpan] {
        let spans = Task.isCancelled ? [] : await spans(of: code, language: language) ?? []
        let (original, parsed, lines) = (source as NSString, code as NSString, CodeLineIndex(text: code))
        let matches = (0..<lines.lineCount).reversed().lazy.reductions((end: range.upperBound, location: NSNotFound, rendered: NSRange())) { previous, line in
            let lineRange = lines.lineRange(forLine: line)
            let lineText = parsed.substring(with: lineRange).trimmingCharacters(in: .newlines)
            let available = NSRange(range.location..<previous.end)
            let match = lineText.isEmpty ? NSRange(location: NSNotFound, length: 0) : original.range(of: lineText, options: [.literal, .backwards], range: available)
            let end = match.location == NSNotFound ? previous.end : match.location
            return (end, match.location, NSRange(location: lineRange.location, length: match.length))
        }
        return matches.filter { $0.location != NSNotFound }.flatMap { match in
            spans.overlapping(match.rendered, at: \.range).map { span in
                CodeSyntaxSpan(range: NSIntersectionRange(span.range, match.rendered).shifted(by: match.location - match.rendered.location), role: span.role)
            }
        }
    }
}

extension Typography.Role { static func heading(_ level: Int) -> Self { [.title, .title2, .title3, .headline][min(max(1, level), 4) - 1] } }

extension PresentationIntent.Kind {
    var tableColumn: Int? {
        switch self {
        case .tableCell(let column): column
        default: nil
        }
    }

    fileprivate var isCodeBlock: Bool {
        switch self {
        case .codeBlock: true
        default: false
        }
    }

    fileprivate var headingLevel: Int? {
        switch self {
        case .header(let level): level
        default: nil
        }
    }
}

extension AttributedString {
    private nonisolated(unsafe) static let linkLabel = /\[((?:\\.|[^\[\]\\]|\[(?:\\.|[^\[\]\\])*\])*)\]/

    static func markdown<Scope: AttributeScope>(
        _ source: String, including scope: Scope.Type = AttributeScopes.FoundationAttributes.self, allowsExtendedAttributes: Bool = false, baseURL: URL?
    ) -> Self {
        func parsed(_ source: String, as syntax: MarkdownParsingOptions.InterpretedSyntax) -> Self {
            let options = MarkdownParsingOptions(
                allowsExtendedAttributes: allowsExtendedAttributes, interpretedSyntax: syntax, failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)
            return switch Result(catching: { try Self(markdown: source, including: scope, options: options, baseURL: baseURL) }) {
            case .success(let text): text
            case .failure: Self(source)
            }
        }
        let text = parsed(source, as: .full)
        let labels = text.runs.contains { run in run.link != nil } ? unsafe source.matches(of: linkLabel).map { match in (range: match.range, written: match.output.1) } : []
        let pieces = text.runs.map { run -> (plain: AttributedSubstring, formatted: Self?) in
            let plain = text[run.range]
            let start: String.Index? = run.link == nil ? nil : run.markdownSourcePosition.flatMap { position in Range(position, in: source) }?.lowerBound
            let label = start.flatMap { start in labels.first { label in label.range.contains(start) }?.written }
            let formatted = label.flatMap { label in label.elementsEqual(plain.characters) ? nil : label }.map { label in (start: label.startIndex, text: parsed(String(label), as: .inlineOnly)) }
            return (plain, formatted.flatMap { label in label.text.characters.elementsEqual(plain.characters) ? label.text.formatting(run, at: label.start, in: source) : nil })
        }
        return pieces.contains { piece in piece.formatted != nil } ? pieces.reduce(into: Self()) { whole, piece in whole.append(piece.formatted ?? Self(piece.plain)) } : text
    }

    private func formatting(_ link: Runs.Run, at start: String.Index, in source: String) -> Self {
        let before = Array(source[..<start].utf8).lines
        let columns = before.last.map { line in line.last?.isLineBreak == true ? 0 : line.count } ?? 0
        let lines = before.count - (columns > 0 ? 1 : 0)
        return runs.reduce(into: Self()) { text, run in
            var attributes = link.attributes.merging(run.attributes, mergePolicy: .keepCurrent)
            attributes.inlinePresentationIntent = (link.inlinePresentationIntent ?? []).union(run.inlinePresentationIntent ?? [])
            attributes.markdownSourcePosition = run.markdownSourcePosition.map { position in
                MarkdownSourcePosition(
                    startLine: lines + position.startLine, startColumn: position.startColumn + (position.startLine == 1 ? columns : 0), endLine: lines + position.endLine,
                    endColumn: position.endColumn + (position.endLine == 1 ? columns : 0))
            }
            text.append(self[run.range].settingAttributes(attributes))
        }
    }

    func sourceRuns(in source: String) -> [(run: Runs.Run, range: NSRange, isExact: Bool)] {
        let lines = Array(source.utf8).lines
        let placed = runs.compactMap { run in run.markdownSourcePosition.map { position in (run: run, position: position) } }
        var margins: [Int: Int] = [:]
        return placed.chunked { left, right in left.position.startLine == right.position.startLine }.flatMap { group -> [(run: Runs.Run, range: NSRange, isExact: Bool)] in
            let (first, components) = (group[group.startIndex].position, group[group.startIndex].run.presentationIntent?.components ?? [])
            let line: ArraySlice<UInt8> = first.startLine <= lines.count ? lines[first.startLine - 1].prefix { byte in !byte.isLineBreak } : []
            let paragraph = components.first?.identity ?? 0
            let marks = line.prefix(first.startColumn - 1).suffix { byte in "*_~`[!<".utf8.contains(byte) }.count
            let content = line.contentOffset(inQuotes: components.count { component in component.kind == .blockQuote })
            let displacement = margins[paragraph].map { margin in content + 1 - margin } ?? 0
            margins[paragraph] = margins[paragraph] ?? first.startColumn - marks
            let inline = group.filter { entry in entry.position.startLine == entry.position.endLine }
            let shift = [0, displacement].first { shift in inline.allSatisfy { run, position in stands(run, at: position.shifted(by: shift), in: line) } }
            let whole = MarkdownSourcePosition(startLine: first.startLine, startColumn: 1, endLine: first.startLine, endColumn: max(1, line.count))
            return (shift == nil ? group.prefix(1) : group).compactMap { run, position in
                let isInline = position.startLine == position.endLine
                return Range(shift.map { shift in isInline ? position.shifted(by: shift) : position } ?? whole, in: source).map { range in (run, NSRange(range, in: source), shift != nil) }
            }
        }
    }

    private func stands(_ run: Runs.Run, at position: MarkdownSourcePosition, in line: ArraySlice<UInt8>) -> Bool {
        let text = Array(String(self[run.range].characters).utf8)
        let columns = (position.startColumn - 1)..<max(position.startColumn - 1, position.endColumn)
        let isInside = columns.lowerBound >= 0 && columns.upperBound <= line.count
        return isInside && (line.dropFirst(columns.lowerBound).prefix(columns.count).contains(text) || !line.contains(text))
    }
}

extension AttributedString.MarkdownSourcePosition {
    fileprivate func shifted(by columns: Int) -> Self { Self(startLine: startLine, startColumn: startColumn + columns, endLine: endLine, endColumn: endColumn + columns) }
}
