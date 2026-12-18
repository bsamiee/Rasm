internal import Algorithms
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CodeHighlighter: Sendable {
    let id = UUID()
    let highlight: @Sendable (String?, String) async -> CodeSyntaxSnapshot?

    public init(_ highlight: @escaping @Sendable (String?, String) async -> CodeSyntaxSnapshot?) { self.highlight = highlight }

    @concurrent func render(_ source: String) async -> CodeSyntaxSnapshot? { await highlight(nil, source) }
}

public struct MarkdownEditingConfiguration: Sendable {
    public enum Link: Equatable, Sendable {
        case document(URL)
        case media(URL)

        public var url: URL {
            switch self {
            case .document(let url), .media(let url): url
            }
        }
    }

    public static let standard = Self()

    let id = UUID()
    let parse: @Sendable (String) -> AttributedString
    let directiveRole: @Sendable (AttributeContainer) -> SyntaxRole?
    let highlight: CodeHighlighter?
    let open: (@MainActor @Sendable (Link) -> Bool)?

    public init(baseURL: URL? = nil, highlight: CodeHighlighter? = nil, open: (@MainActor @Sendable (Link) -> Bool)? = nil) {
        parse = { source in
            switch Result(catching: { try AttributedString(markdown: source, options: .init(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true), baseURL: baseURL) }
            ) {
            case .success(let parsed): parsed
            case .failure: AttributedString(source)
            }
        }
        directiveRole = { _ in nil }
        self.highlight = highlight
        self.open = open
    }

    public init<Scope: AttributeScope>(
        directives: Scope.Type, baseURL: URL? = nil, highlight: CodeHighlighter? = nil, role: @escaping @Sendable (AttributeContainer) -> SyntaxRole?,
        open: (@MainActor @Sendable (Link) -> Bool)? = nil
    ) {
        parse = { source in
            switch Result(catching: {
                try AttributedString(
                    markdown: source, including: directives, options: .init(allowsExtendedAttributes: true, failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true),
                    baseURL: baseURL)
            }) {
            case .success(let parsed): parsed
            case .failure: AttributedString(source)
            }
        }
        directiveRole = role
        self.highlight = highlight
        self.open = open
    }
}

struct MarkdownSourceRendering: Sendable {
    struct Run: Sendable {
        let range: NSRange
        let intent: InlinePresentationIntent
        let level: Int?
        let target: MarkdownEditingConfiguration.Link?
        let role: SyntaxRole?
    }

    let runs: [Run]
    let syntax: CodeSyntaxSnapshot?

    func shifted(replacing range: NSRange, delta: Int, documentLength: Int) -> Self {
        let oldUpper = range.upperBound
        let shiftedRuns: [Run] = runs.compactMap { run in
            switch (run.range.upperBound <= range.location, run.range.location >= oldUpper) {
            case (true, _): run.range.upperBound <= documentLength ? run : nil
            case (_, true):
                let next = NSRange(location: run.range.location + delta, length: run.range.length)
                return next.location >= 0 && next.upperBound <= documentLength
                    ? Run(range: next, intent: run.intent, level: run.level, target: run.target, role: run.role) : nil
            default: nil
            }
        }
        return Self(runs: shiftedRuns, syntax: syntax.map { CodeSyntaxSnapshot(source: $0.source, spans: $0.renderingSpans.shifted(replacing: range, delta: delta, documentLength: documentLength)) })
    }

    func shifted(by edit: EditorSourceEdit, documentLength: Int) -> Self {
        let shiftedRuns: [Run] = runs.compactMap { run in
            edit.shiftedUntouchedRange(run.range, documentLength: documentLength).map { next in
                Run(range: next, intent: run.intent, level: run.level, target: run.target, role: run.role)
            }
        }
        return Self(runs: shiftedRuns, syntax: syntax.map { CodeSyntaxSnapshot(source: $0.source, spans: $0.renderingSpans.shifted(by: edit, documentLength: documentLength)) })
    }

    @concurrent static func render(_ source: String, configuration: MarkdownEditingConfiguration) async -> Self {
        let parsed = configuration.parse(source)
        let sourceRuns = parsed.runs.compactMap { run in run.markdownSourcePosition.flatMap { Range($0, in: source) }.map { (run, NSRange($0, in: source)) } }
        let runs = sourceRuns.map { run, range in
            let header = run.presentationIntent?.components.compactMap { component in
                switch component.kind {
                case .header(let level): level
                default: nil
                }
            }.first
            let isCode =
                run.presentationIntent?.components.contains { component in
                    switch component.kind {
                    case .codeBlock: true
                    default: false
                    }
                } ?? false
            return Run(
                range: range, intent: isCode ? .code : run.inlinePresentationIntent ?? [], level: header,
                target: run.imageURL.map(MarkdownEditingConfiguration.Link.media) ?? run.link.map(MarkdownEditingConfiguration.Link.document), role: configuration.directiveRole(run.attributes))
        }
        let spans = await withTaskGroup(of: (Int, [CodeSyntaxSpan]).self) { group in
            switch configuration.highlight {
            case let highlighter?:
                sourceRuns.forEach { run, range in
                    let block: (language: String?, code: String)? = run.presentationIntent?.components.first.flatMap { component in
                        switch component.kind {
                        case .codeBlock(let language): (language, String(parsed[run.range].characters))
                        default: nil
                        }
                    }
                    switch block {
                    case let block?:
                        group.addTask {
                            let running = !Task.isCancelled
                            let snapshot = running ? await highlighter.highlight(block.language, block.code) : nil
                            let spans = snapshot.flatMap { snapshot in snapshot.matches(block.code) ? snapshot.renderingSpans : nil } ?? []
                            let original = source as NSString
                            let parsedCode = block.code as NSString
                            let lines = CodeLineIndex(text: block.code)
                            let matches = (0..<lines.lineCount).reversed().lazy.reductions((end: range.upperBound, location: NSNotFound, rendered: NSRange())) { previous, line in
                                let lineRange = lines.lineRange(forLine: line)
                                let lineText = parsedCode.substring(with: lineRange).trimmingCharacters(in: .newlines)
                                let available = NSRange(range.location..<previous.end)
                                let match = lineText.isEmpty ? NSRange(location: NSNotFound, length: 0) : original.range(of: lineText, options: [.literal, .backwards], range: available)
                                let end = match.location == NSNotFound ? previous.end : match.location
                                return (end, match.location, NSRange(location: lineRange.location, length: match.length))
                            }
                            let mapped: [CodeSyntaxSpan] = matches.filter { $0.location != NSNotFound }.flatMap { match in
                                let start = spans.partitioningIndex { span in span.range.upperBound > match.rendered.location }
                                return spans[start...].prefix { span in span.range.location < match.rendered.upperBound }.map { span in
                                    let intersection = NSIntersectionRange(span.range, match.rendered)
                                    return CodeSyntaxSpan(range: NSRange(location: match.location + intersection.location - match.rendered.location, length: intersection.length), role: span.role)
                                }
                            }
                            return (range.location, mapped)
                        }
                    case nil: break
                    }
                }
            case nil: break
            }
            let blocks = await group.reduce(into: [(Int, [CodeSyntaxSpan])]()) { blocks, block in blocks.append(block) }
            return blocks.sorted { first, next in first.0 < next.0 }.flatMap(\.1)
        }
        let syntax = spans.isEmpty ? nil : CodeSyntaxSnapshot(source: source, spans: spans)
        return Self(runs: runs, syntax: syntax)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MarkdownEditor: View {
    private let title: LocalizedStringResource
    private let session: EditorSession
    private let configuration: MarkdownEditingConfiguration
    private let scrollToken: ScrollToken?

    public init(_ title: LocalizedStringResource, session: EditorSession, configuration: MarkdownEditingConfiguration = .standard, scrollToken: ScrollToken? = nil) {
        self.title = title
        self.session = session
        self.configuration = configuration
        self.scrollToken = scrollToken
    }

    public var body: some View {
        EditorHost(
            title: title, session: session, presentation: session.presentation, mode: .markdown(configuration),
            configuration: .init(showsLineNumbers: false, wrapsLines: true, highlightsCurrentLine: false), scrollToken: scrollToken
        ).windowFocusScope()
    }
}
