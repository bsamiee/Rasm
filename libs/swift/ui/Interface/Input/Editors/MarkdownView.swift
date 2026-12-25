internal import Algorithms
internal import AppKit
internal import Color
private import Concurrency
private import Containers
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MarkdownNode: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case intent(Int)
        case text(Int)
    }

    private nonisolated(unsafe) static let lineBreak = #/(?i)<br\s*/?>/#

    let id: ID
    let kind: PresentationIntent.Kind?
    let task: (isCompleted: Bool, box: Int?)?
    let text: AttributedString
    let children: [Self]

    static func parse(_ source: String, baseURL: URL?) -> [Self] {
        let options = AttributedString.MarkdownParsingOptions(failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)
        let text: AttributedString =
            switch Result(catching: { try AttributedString(markdown: source, options: options, baseURL: baseURL) }) {
            case .success(let parsed): parsed
            case .failure: AttributedString(source)
            }
        return nodes(text.runs[\.presentationIntent].map { intent, range in (path: (intent?.components ?? [])[...], text: text[range]) }, in: source)
    }

    private static func nodes(_ runs: [(path: ArraySlice<PresentationIntent.IntentType>, text: AttributedSubstring)], in source: String) -> [Self] {
        runs.chunked(on: { run in run.path.last }).enumerated().map { offset, group in
            let (intent, groupRuns) = group
            var runs = groupRuns.map { run in (path: run.path.dropLast(), text: run.text) }
            let opening = runs[0].text
            let isCompleted: Bool? =
                switch (intent?.kind, runs[0].path.last?.kind, String(opening.characters.prefix(4))) {
                case (.listItem, .paragraph, "[x] "), (.listItem, .paragraph, "[X] "): true
                case (.listItem, .paragraph, "[ ] "): false
                default: nil
                }
            let box = opening.runs.first?.markdownSourcePosition.flatMap { position in Range(position, in: source) }.map { range in NSRange(range, in: source).location + 1 }
            runs[0].text = opening[opening.characters.index(opening.startIndex, offsetBy: isCompleted == nil ? 0 : 4)...]
            let (own, nested) = runs.partitioned { run in !run.path.isEmpty }
            let text = own.reduce(into: AttributedString()) { text, run in
                text.append(breakingLines(run.text))
                text.presentationIntent = nil
                text.markdownSourcePosition = nil
            }
            let id = intent.map { ID.intent($0.identity) } ?? .text(offset)
            return Self(id: id, kind: intent?.kind, task: isCompleted.map { isCompleted in (isCompleted, box) }, text: text, children: nodes(nested, in: source))
        }
    }

    private static func breakingLines(_ text: AttributedSubstring) -> AttributedString {
        text.runs.reduce(into: AttributedString()) { broken, run in
            let breaks = unsafe run.inlinePresentationIntent == .inlineHTML && String(text[run.range].characters).wholeMatch(of: lineBreak) != nil
            broken.append(breaks ? AttributedString("\n") : AttributedString(text[run.range]))
        }
    }
}

struct MarkdownSection: Identifiable, Sendable {
    let id: Int
    let offset: Int
    let nodes: [MarkdownNode]

    @concurrent static func sections(of source: String, baseURL: URL?, reusing known: [MarkdownBlock: [MarkdownNode]]) async -> (sections: [Self], blocks: [MarkdownBlock: [MarkdownNode]]) {
        let blocks = MarkdownBlock.blocks(of: source)
        let nodes = Dictionary(blocks.uniqued().map { block in (block, known[block] ?? MarkdownNode.parse(block.source, baseURL: baseURL)) }, uniquingKeysWith: { first, _ in first })
        let offsets = blocks.lazy.map(\.utf16Length).reductions(0, +)
        let sections = zip(blocks, offsets).enumerated().map { index, block in Self(id: index, offset: block.1, nodes: nodes[block.0] ?? []) }
        return (sections.filter { section in !section.nodes.isEmpty }, nodes)
    }
}

@MainActor @Observable final class MarkdownRendering {
    struct Request: Hashable, Sendable {
        let source: String
        let baseURL: URL?
    }

    private static var cache = BoundedCache<Request, [MarkdownSection]>(capacity: 32)

    private(set) var sections: [MarkdownSection]?
    @ObservationIgnored private var parsed: (baseURL: URL?, blocks: [MarkdownBlock: [MarkdownNode]]) = (nil, [:])
    @ObservationIgnored private var issued = 0
    @ObservationIgnored private var shown = 0
    @ObservationIgnored private lazy var worker = Worker<(request: Request, order: Int)>(name: "Markdown", bufferingPolicy: .bufferingNewest(1)) { [weak self] work in
        await self?.render(work.request, order: work.order)
    }

    static func cached(_ request: Request) -> [MarkdownSection]? { cache.peek(request) }

    func show(_ request: Request) {
        issued += 1
        switch Self.cache[request] {
        case let held?: (sections, shown) = (held, issued)
        case nil: worker.yield((request, issued))
        }
    }

    private func render(_ request: Request, order: Int) async {
        let known = parsed.baseURL == request.baseURL ? parsed.blocks : [:]
        let (rendered, blocks) = await MarkdownSection.sections(of: request.source, baseURL: request.baseURL, reusing: known)
        parsed = (request.baseURL, blocks)
        Self.cache[request] = rendered
        (sections, shown) = order > shown ? (rendered, order) : (sections, shown)
    }
}

@MainActor private final class MarkdownCodeBlockCache {
    struct Key: Equatable {
        let language: String?
        let code: String
        let syntax: ResolvedSyntaxTheme
    }

    private var cached: (key: Key, text: AttributedString)?

    func text(language: String?, code: String, syntax: ResolvedSyntaxTheme, highlight: (String?, String) -> CodeSyntaxSnapshot?) -> AttributedString {
        let key = Key(language: language, code: code, syntax: syntax)
        switch cached {
        case let hit? where hit.key == key: return hit.text
        default:
            let snapshot = highlight(language, code)
            let spans = snapshot.flatMap { snapshot in snapshot.matches(code) ? snapshot.renderingSpans : nil } ?? []
            let rendered = spans.reduce(into: AttributedString(code)) { text, span in
                switch Range(span.range, in: text) {
                case let range?: text[range].foregroundColor = syntax[span.role].swiftUIColor
                case nil: break
                }
            }
            cached = (key, rendered)
            return rendered
        }
    }
}

public struct MarkdownView: View {
    private let request: MarkdownRendering.Request
    private let highlight: (String?, String) -> CodeSyntaxSnapshot?
    private let onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.syntaxTheme) private var syntaxTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @State private var rendering = MarkdownRendering()

    public init(
        _ source: String, baseURL: URL? = nil, highlight: @escaping (String?, String) -> CodeSyntaxSnapshot? = { _, _ in nil }, onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)? = nil
    ) {
        request = .init(source: source, baseURL: baseURL)
        self.highlight = highlight
        self.onToggle = onToggle
    }

    public var body: some View {
        let sections = rendering.sections ?? MarkdownRendering.cached(request) ?? []
        let syntax = syntaxTheme.resolved(palette: theme.colors, colorScheme: colorScheme, contrast: contrast)
        LazyVStack(alignment: .leading, spacing: theme.spacing.sm) {
            ForEach(sections) { section in
                MarkdownNodesView(
                    nodes: section.nodes, spacing: theme.spacing.sm, syntax: syntax, highlight: highlight,
                    toggle: onToggle.map { _ in { @MainActor box, isOn in toggle(at: section.offset + box, isOn) } })
            }
        }.font(theme.typography.body).foregroundStyle(theme.colors.primary).textSelection(.enabled).onChange(of: request, initial: true) { _, request in rendering.show(request) }
    }

    private func toggle(at box: Int, _ isOn: Bool) {
        let source = request.source as NSString
        let isBox = box > 0 && box + 1 < source.length && ["[ ]", "[x]", "[X]"].contains(source.substring(with: NSRange(location: box - 1, length: 3)))
        switch Range(NSRange(location: box, length: 1), in: request.source) {
        case let range? where isBox: onToggle?(range, isOn)
        default: ()
        }
    }
}

private struct MarkdownNodesView: View {
    let nodes: [MarkdownNode]
    let spacing: CGFloat
    let syntax: ResolvedSyntaxTheme
    let highlight: (String?, String) -> CodeSyntaxSnapshot?
    let toggle: (@MainActor (Int, Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics

    var body: some View { LazyVStack(alignment: .leading, spacing: spacing) { ForEach(nodes) { node in content(node) } } }

    @ContentBuilder private func content(_ node: MarkdownNode) -> some View {
        switch node.kind {
        case .header(let level):
            Text(node.text).font(theme.typography.font(for: [Typography.Role.title, .title2, .title3, .headline][min(level, 4) - 1])).padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs)
                .accessibilityAddTraits(.isHeader).accessibilityHeading(AccessibilityHeadingLevel(rawValue: UInt(clamping: level)) ?? .unspecified)

        case .codeBlock(let language):
            let code = String(node.text.characters.dropLast(node.text.characters.last == "\n" ? 1 : 0))
            MarkdownCodeBlockView(language: language, code: code, syntax: syntax, highlight: highlight)

        case .blockQuote:
            HStack(alignment: .top, spacing: theme.spacing.sm) {
                Capsule().fill(theme.colors.accent).frame(width: metrics.blockquoteBarWidth)
                Self(nodes: node.children, spacing: theme.spacing.xs, syntax: syntax, highlight: highlight, toggle: toggle).foregroundStyle(theme.colors.secondary)
            }.padding(.vertical, theme.spacing.xxs)

        case .orderedList, .unorderedList:
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(node.children) { item in
                    HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                        Group {
                            switch (item.task, node.kind, item.kind) {
                            case (let task?, _, _):
                                MarkdownTaskBox(isCompleted: task.isCompleted, toggle: task.box.flatMap { box in toggle.map { toggle in { @MainActor isOn in toggle(box, isOn) } } })
                            case (nil, .orderedList, .listItem(let ordinal)): Text(verbatim: "\(ordinal).").monospacedDigit()
                            default: Text(verbatim: "•")
                            }
                        }.font(theme.typography.callout).foregroundStyle(theme.colors.secondary)
                        Self(nodes: item.children, spacing: theme.spacing.xxs, syntax: syntax, highlight: highlight, toggle: toggle)
                    }
                }
            }.padding(.leading, theme.spacing.sm)

        case .thematicBreak: Divider()

        case .table(let columns):
            Grid(alignment: .leading, horizontalSpacing: theme.spacing.md, verticalSpacing: theme.spacing.xs) {
                GridRow { cells(of: node.children.first { row in row.kind == .tableHeaderRow }, columns: columns).font(theme.typography.headline) }
                Divider()
                ForEach(node.children.filter { row in row.kind != .tableHeaderRow }) { row in GridRow { cells(of: row, columns: columns) } }
            }.padding(theme.spacing.sm).surface(.opaque(.surface), in: theme.surfaceShape(.control))

        default: Text(node.text)
        }
    }

    private func cells(of row: MarkdownNode?, columns: [PresentationIntent.TableColumn]) -> some View {
        ForEach(columns.indexed(), id: \.index) { column, style in
            let cell = row?.children.first { cell in cell.kind == .tableCell(columnIndex: column) }
            Text(cell?.text ?? AttributedString()).gridColumnAlignment(style.alignment.horizontal)
        }
    }
}

private struct MarkdownTaskBox: View {
    let isCompleted: Bool
    let toggle: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme

    var body: some View {
        switch toggle {
        case let toggle?: Toggle(isOn: Binding(get: { isCompleted }, set: toggle)) { EmptyView() }.toggleStyle(.checkbox).labelsHidden().accessibilityLabel(state)
        case nil: Image(systemName: isCompleted ? "checkmark.square.fill" : "square").foregroundStyle(isCompleted ? theme.colors.accent : theme.colors.secondary).accessibilityLabel(state)
        }
    }

    private var state: Text { Text(isCompleted ? "Completed" : "Not completed", bundle: .module) }
}

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let syntax: ResolvedSyntaxTheme
    let highlight: (String?, String) -> CodeSyntaxSnapshot?

    @Environment(\.theme) private var theme
    @State private var cache = MarkdownCodeBlockCache()

    var body: some View {
        let shape = theme.surfaceShape(.control)
        let text = cache.text(language: language, code: code, syntax: syntax, highlight: highlight)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                language.map { language in Text(verbatim: language).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary) }
                Spacer(minLength: 0)
                CopyFeedbackButton(Text("Copy code", bundle: .module)) {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(code, forType: .string)
                }
            }

            ScrollView(.horizontal) {
                Text(text).accessibilityTextContentType(.sourceCode).font(theme.typography.code).foregroundStyle(syntax[.plain].swiftUIColor).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(theme.spacing.sm).background(syntax.canvas.swiftUIColor, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PresentationIntent.TableColumn.Alignment {
    fileprivate var horizontal: HorizontalAlignment {
        switch self {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        @unknown default: .leading
        }
    }
}
