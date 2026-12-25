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
    let assistance: TextAssistance
    let marks: MarkdownMarks
    let open: (@MainActor @Sendable (Link) -> Bool)?

    public init<Scope: AttributeScope>(
        directives: Scope.Type = AttributeScopes.FoundationAttributes.self, allowsExtendedAttributes: Bool? = nil, baseURL: URL? = nil, highlight: CodeHighlighter? = .standard,
        assistance: TextAssistance = .prose, marks: MarkdownMarks = .shown, role: @escaping @Sendable (AttributeContainer) -> SyntaxRole? = { _ in nil },
        open: (@MainActor @Sendable (Link) -> Bool)? = nil
    ) {
        let extends = allowsExtendedAttributes ?? (Scope.self != AttributeScopes.FoundationAttributes.self)
        parse = { source in AttributedString.markdown(source, including: directives, allowsExtendedAttributes: extends, baseURL: baseURL) }
        directiveRole = role
        self.highlight = highlight
        self.assistance = assistance
        self.marks = marks
        self.open = open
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

    @concurrent static func render(_ source: String, configuration: MarkdownEditingConfiguration, reusing known: [MarkdownBlock: Self] = [:]) async -> (whole: Self, blocks: [MarkdownBlock: Self]) {
        let blocks = MarkdownBlock.blocks(of: source)
        let fresh = await blocks.uniqued().filter { block in known[block] == nil }.concurrentMap { block in (block, await render(block, configuration: configuration)) }
        let current = Set(blocks)
        let renderings = known.filter { entry in current.contains(entry.key) }.merging(fresh) { _, new in new }
        let whole = blocks.reduce(into: (offset: 0, rendering: Self(runs: [], spans: []))) { whole, block in
            let offset = whole.offset
            let placed = renderings[block]?.moved { range in NSRange(location: range.location + offset, length: range.length) }
            whole.rendering.runs += placed?.runs ?? []
            whole.rendering.spans += placed?.spans ?? []
            whole.offset += block.utf16Length
        }
        return (whole.rendering, renderings)
    }

    @concurrent private static func render(_ block: MarkdownBlock, configuration: MarkdownEditingConfiguration) async -> Self {
        let source = block.source
        let parsed = configuration.parse(source)
        let placed = parsed.sourceRuns(in: source).filter { entry in entry.range.upperBound <= block.utf16Length }
        let runs = placed.map { run, range in
            let kinds = run.presentationIntent?.components.map(\.kind) ?? []
            return Run(
                range: range, intent: kinds.contains { kind in kind.isCodeBlock } ? .code : run.inlinePresentationIntent ?? [], level: kinds.lazy.compactMap(\.headingLevel).first,
                target: run.imageURL.map(MarkdownEditingConfiguration.Link.media) ?? run.link.map(MarkdownEditingConfiguration.Link.document), role: configuration.directiveRole(run.attributes),
                isCell: kinds.contains { kind in kind.isTableCell })
        }
        let code = placed.compactMap { run, range -> (language: String?, text: String, range: NSRange)? in
            switch run.presentationIntent?.components.first?.kind {
            case .codeBlock(let language)?: (language, String(parsed[run.range].characters), range)
            default: nil
            }
        }
        let spans = await code.concurrentMap { block in await configuration.highlight?.spans(of: block.text, language: block.language, at: block.range, in: source) ?? [] }.flatMap(\.self)
        return Self(runs: runs, spans: spans.isEmpty ? [] : CodeSyntaxSnapshot(source: source, spans: spans).renderingSpans)
    }
}

public struct MarkdownEditor: View {
    private let title: LocalizedStringResource
    private let session: EditorSession
    private let configuration: MarkdownEditingConfiguration
    private let prompt: LocalizedStringResource?
    private let formattingBar: Visibility
    private let commands: [RichTextCommand]
    private let scrollToken: ScrollToken?

    @FocusState private var isEditorFocused: Bool
    @State private var formatting = MarkdownFormatting()

    public init(
        _ title: LocalizedStringResource, session: EditorSession, configuration: MarkdownEditingConfiguration = .standard, prompt: LocalizedStringResource? = nil,
        formattingBar: Visibility = .automatic, commands: [RichTextCommand] = RichTextCommand.markdown, scrollToken: ScrollToken? = nil
    ) {
        self.title = title
        self.session = session
        self.configuration = configuration
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = commands
        self.scrollToken = scrollToken
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RichTextCommandBar(commands: commands, visibility: formattingBar, isEditorFocused: isEditorFocused) {
                formatting.active(commands, in: session, configuration: configuration)
            } apply: { command in
                formatting.apply(command, to: session, configuration: configuration)
            }
            EditorHost(
                title: title, session: session, presentation: session.presentation, mode: .markdown(configuration),
                configuration: .init(showsLineNumbers: false, wrapsLines: true, highlightsCurrentLine: false, assistance: configuration.assistance), prompt: prompt, scrollToken: scrollToken
            ).focused($isEditorFocused)
        }.windowFocusScope()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeHighlighter {
    fileprivate func spans(of code: String, language: String?, at range: NSRange, in source: String) async -> [CodeSyntaxSpan] {
        let snapshot = Task.isCancelled ? nil : await highlight(language, code)
        let spans = snapshot.flatMap { snapshot in snapshot.matches(code) ? snapshot.renderingSpans : nil } ?? []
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
            let start = spans.partitioningIndex { span in span.range.upperBound > match.rendered.location }
            return spans[start...].prefix { span in span.range.location < match.rendered.upperBound }.map { span in
                let intersection = NSIntersectionRange(span.range, match.rendered)
                return CodeSyntaxSpan(range: NSRange(location: match.location + intersection.location - match.rendered.location, length: intersection.length), role: span.role)
            }
        }
    }
}

extension MarkdownMarks {
    static func ranges(in line: String, at location: Int, runs: some Collection<MarkdownSourceRendering.Run>) -> RangeSet<Int> {
        let end = location + line.trimmingSuffix(while: \.isNewline).utf16.count
        let start = min(end, location + (MarkdownLineOpening(line[...])?.length ?? 0))
        let covered = RangeSet(runs.map { run in run.range.lowerBound..<run.range.upperBound })
        return runs.isEmpty || runs.contains(where: \.isCell) ? RangeSet() : RangeSet(start..<end).subtracting(covered)
    }

    func apply(to line: NSMutableAttributedString, at range: NSRange, runs: [MarkdownSourceRendering.Run], isRevealed: Bool, dimmed: NSColor) {
        let start = runs.partitioningIndex { run in run.range.upperBound > range.location }
        let marks = self == .shown ? RangeSet() : Self.ranges(in: line.string, at: range.location, runs: runs[start...].prefix { run in run.range.location < range.upperBound })
        let vanishing = NSFont.systemFont(ofSize: 0.1)
        let look: [NSAttributedString.Key: Any] = self == .hidden && !isRevealed ? [.font: vanishing, .kern: -vanishing.pointSize, .foregroundColor: NSColor.clear] : [.foregroundColor: dimmed]
        marks.ranges.forEach { mark in line.addAttributes(look, range: NSRange(location: mark.lowerBound - range.location, length: mark.count)) }
    }
}

extension PresentationIntent.Kind {
    fileprivate var isTableCell: Bool {
        switch self {
        case .tableCell: true
        default: false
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
        let before = source[..<start].utf8
        let (lines, columns) = (before.count { byte in byte == 10 }, before.reversed().prefix { byte in byte != 10 }.count)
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

    func sourceRuns(in source: String) -> [(run: Runs.Run, range: NSRange)] {
        let lines = source.utf8.split(separator: 10, omittingEmptySubsequences: false)
        let positioned = runs.compactMap { run in run.markdownSourcePosition.map { position in (run: run, position: position) } }
        return positioned.chunked { left, right in left.position.startLine == right.position.startLine }.flatMap { group -> [(run: Runs.Run, range: NSRange)] in
            let inline = group.filter { entry in entry.position.startLine == entry.position.endLine }
            let number = (group.first?.position.startLine ?? 0) - 1
            let words = inline.map { entry in (column: entry.position.startColumn, text: Array(String(self[entry.run.range].characters).utf8)) }
            let shift = lines.indices.contains(number) ? Self.columnShift(of: words, in: Array(lines[number])) : 0
            return group.compactMap { run, position in
                let moved = position.startLine == position.endLine ? shift : 0
                let corrected = MarkdownSourcePosition(startLine: position.startLine, startColumn: position.startColumn + moved, endLine: position.endLine, endColumn: position.endColumn + moved)
                return Range(corrected, in: source).map { range in (run, NSRange(range, in: source)) }
            }
        }
    }

    static func columnShift(of words: [(column: Int, text: [UInt8])], in line: [UInt8], limit: Int = 256) -> Int {
        let fitting = { (shift: Int) in words.count { word in line.dropFirst(max(0, word.column - 1 + shift)).starts(with: word.text) } }
        let room = line.count - (words.last.map { word in word.column - 1 + word.text.count } ?? 0)
        let first = 1 - (words.first?.column ?? 1)
        let shifts = (max(-limit, min(first, room, 0))...min(limit, max(0, room))).sorted { left, right in abs(left) < abs(right) }
        return fitting(0) == words.count ? 0 : shifts.first { shift in fitting(shift) == words.count } ?? shifts.max { left, right in fitting(left) < fitting(right) } ?? 0
    }
}
