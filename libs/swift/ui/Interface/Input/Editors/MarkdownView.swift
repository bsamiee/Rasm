internal import AppKit
internal import Color
internal import ColorStyles
private import Concurrency
private import Containers
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class MarkdownRendering {
    struct Request: Hashable, Sendable {
        let source: String
        let baseURL: URL?
    }

    private static var cache = BoundedCache<Request, [MarkdownSection]>(capacity: 32)

    private(set) var sections: [MarkdownSection]?
    @ObservationIgnored private var parsed: (baseURL: URL?, blocks: [MarkdownBlock: [MarkdownNode]]) = (nil, [:])
    @ObservationIgnored private var source: String?
    @ObservationIgnored private var issued = 0
    @ObservationIgnored private var shown = 0
    @ObservationIgnored private lazy var worker = Worker<(request: Request, order: Int)>(name: "Markdown", bufferingPolicy: .bufferingNewest(1)) { [weak self] work in
        await self?.render(work.request, order: work.order)
    }

    static func cached(_ request: Request) -> [MarkdownSection]? { cache.peek(request) }

    func show(_ request: Request) {
        issued += 1
        switch Self.cache[request] {
        case let held?: (sections, source, shown) = (held, request.source, issued)
        case nil: worker.yield((request, issued))
        }
    }

    private func render(_ request: Request, order: Int) async {
        let known = parsed.baseURL == request.baseURL ? parsed.blocks : [:]
        let (rendered, blocks) = await MarkdownSection.sections(of: request.source, baseURL: request.baseURL, reusing: known)
        parsed = (request.baseURL, blocks)
        Self.cache[request] = rendered
        (sections, source, shown) = order > shown ? (rendered, request.source, order) : (sections, source, shown)
    }

    func shows(_ text: String) -> Bool { source.map { source in source == text } ?? true }
}

public struct MarkdownImage: View {
    private let url: URL
    private let description: String

    @Environment(\.theme) private var theme

    public init(_ url: URL, description: String) { (self.url, self.description) = (url, description) }

    public var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                ViewThatFits(in: .horizontal) {
                    image
                    image.resizable().scaledToFit()
                }
            default: Text(verbatim: description).foregroundStyle(theme.colors.secondary)
            }
        }.accessibilityLabel(Text(verbatim: description))
    }
}

public struct MarkdownView<Picture: View>: View {
    private let request: MarkdownRendering.Request
    private let highlight: CodeHighlighter?
    private let onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)?
    private let picture: (URL, String) -> Picture

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var rendering = MarkdownRendering()

    public init(
        _ source: String, baseURL: URL? = nil, highlight: CodeHighlighter? = .standard, onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)? = nil,
        @ContentBuilder picture: @escaping (URL, String) -> Picture
    ) {
        request = .init(source: source, baseURL: baseURL)
        self.highlight = highlight
        self.onToggle = onToggle
        self.picture = picture
    }

    public var body: some View {
        let sections = rendering.sections ?? MarkdownRendering.cached(request) ?? []
        let syntax = theme.colors.resolved(for: colorScheme, contrast: contrast)
        LazyVStack(alignment: .leading, spacing: theme.spacing.sm) {
            ForEach(sections) { section in
                MarkdownNodesView(
                    nodes: section.nodes, spacing: theme.spacing.sm, syntax: syntax, highlight: highlight,
                    toggle: onToggle.map { _ in { @MainActor box, isOn in toggle(at: section.offset + box, isOn) } }, picture: picture)
            }
        }.textRole(.reading).foregroundStyle(theme.colors.primary).textSelection(.enabled).onChange(of: request, initial: true) { _, request in rendering.show(request) }
    }

    private func toggle(at box: Int, _ isOn: Bool) {
        let source = request.source as NSString
        let isBox = rendering.shows(request.source) && box > 0 && box + 1 < source.length && ["[ ]", "[x]", "[X]"].contains(source.substring(with: NSRange(location: box - 1, length: 3)))
        (isBox ? Range(NSRange(location: box, length: 1), in: request.source) : nil).flatMap { range in onToggle?(range, isOn) }
    }
}

extension MarkdownView where Picture == MarkdownImage {
    public init(_ source: String, baseURL: URL? = nil, highlight: CodeHighlighter? = .standard, onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)? = nil) {
        self.init(source, baseURL: baseURL, highlight: highlight, onToggle: onToggle) { url, description in MarkdownImage(url, description: description) }
    }
}

private struct MarkdownNodesView<Picture: View>: View {
    let nodes: [MarkdownNode]
    let spacing: CGFloat
    let syntax: ResolvedPalette
    let highlight: CodeHighlighter?
    let toggle: (@MainActor (Int, Bool) -> Void)?
    let picture: (URL, String) -> Picture

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics
    @State private var room = CGFloat.infinity

    var body: some View { LazyVStack(alignment: .leading, spacing: spacing) { ForEach(nodes) { node in content(node) } } }

    @ContentBuilder private func content(_ node: MarkdownNode) -> some View {
        switch node.kind {
        case .header(let level):
            line(node).textRole([Typography.Role.title, .title2, .title3, .headline][min(level, 4) - 1]).padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs).accessibilityAddTraits(
                .isHeader
            ).accessibilityHeading(AccessibilityHeadingLevel(rawValue: UInt(clamping: level)) ?? .unspecified)

        case .codeBlock(let language):
            let code = String(node.text.characters.dropLast(node.text.characters.last == "\n" ? 1 : 0))
            MarkdownCodeBlockView(language: language, code: code, syntax: syntax, highlight: highlight)

        case .blockQuote:
            HStack(alignment: .top, spacing: theme.spacing.sm) {
                Capsule().fill(theme.colors.accent).frame(width: metrics.blockquoteBarWidth)
                nested(node, spacing: theme.spacing.xs).foregroundStyle(theme.colors.secondary)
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
                        }.textRole(.callout).foregroundStyle(theme.colors.secondary)
                        nested(item, spacing: theme.spacing.xxs)
                    }
                }
            }.padding(.leading, theme.spacing.sm)

        case .thematicBreak: Divider()

        case .table(let columns): table(node, columns: columns)

        default: line(node)
        }
    }

    private func nested(_ node: MarkdownNode, spacing: CGFloat) -> Self { Self(nodes: node.children, spacing: spacing, syntax: syntax, highlight: highlight, toggle: toggle, picture: picture) }

    @ContentBuilder private func line(_ node: MarkdownNode) -> some View {
        switch node.children.isEmpty {
        case true: Text(node.text)
        case false:
            FlowLayout(spacing: theme.spacing.xs, lineSpacing: theme.spacing.xs) {
                ForEach(node.children) { part in
                    switch part.picture {
                    case let url?: picture(url, String(part.text.characters))
                    case nil: Text(part.text)
                    }
                }
            }
        }
    }

    private func table(_ node: MarkdownNode, columns: [PresentationIntent.TableColumn]) -> some View {
        let cells = node.children.enumerated().flatMap { row, line in
            columns.enumerated().map { column, style in
                MarkdownTableCell(
                    id: row * columns.count + column, node: line.children.first { cell in cell.kind == .tableCell(columnIndex: column) }, alignment: style.alignment.horizontal,
                    isHeader: line.kind == .tableHeaderRow)
            }
        }
        let widest = columns.indices.compactMap { column -> MarkdownTableCell? in
            let words = stride(from: column, to: cells.count, by: columns.count).map { index in (cell: cells[index], length: cells[index].longestWord.count) }
            return words.max { left, right in left.length < right.length }?.cell
        }
        return ScrollView(.horizontal) {
            MarkdownTableLayout(columns: columns.count, room: room, spacing: CGSize(width: theme.spacing.md, height: theme.spacing.xs)) {
                ForEach(widest) { cell in Text(verbatim: cell.longestWord).textRole(.headline).fixedSize().hidden().accessibilityHidden(true) }
                Divider()
                ForEach(cells) { cell in content(of: cell).frame(maxWidth: .infinity, alignment: Alignment(horizontal: cell.alignment, vertical: .top)).textRole(cell.isHeader ? .headline : .reading) }
            }
        }.scrollBounceBehavior(.basedOnSize, axes: .horizontal).onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            room = width
        }.padding(theme.spacing.sm).surface(.opaque(.surface), in: theme.surfaceShape(.control))
    }

    @ContentBuilder private func content(of cell: MarkdownTableCell) -> some View {
        switch cell.node {
        case let node?: line(node)
        case nil: Text(verbatim: "")
        }
    }
}

private struct MarkdownTableCell: Identifiable {
    let id: Int
    let node: MarkdownNode?
    let alignment: HorizontalAlignment
    let isHeader: Bool

    var longestWord: String {
        let words = node.map { node in String(node.text.characters).split(whereSeparator: \.isWhitespace) } ?? []
        return words.max { left, right in left.count < right.count }.map(String.init) ?? ""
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
    private struct Request: Equatable {
        let language: String?
        let code: String
        let highlighter: CodeHighlighter.ID?
    }

    let language: String?
    let code: String
    let syntax: ResolvedPalette
    let highlight: CodeHighlighter?

    @Environment(\.theme) private var theme
    @State private var snapshot: CodeSyntaxSnapshot?

    var body: some View {
        let shape = theme.surfaceShape(.control)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                language.map { language in Text(verbatim: language).textRole(.caption2).foregroundStyle(theme.colors.secondary) }
                Spacer(minLength: 0)
                CopyButton(Text(.copyCode), text: code).labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle)).actionPresentation(.icon)
            }

            ScrollView(.horizontal) {
                Text(styled).accessibilityTextContentType(.sourceCode).textRole(.code).foregroundStyle(syntax[.plain].swiftUIColor).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(theme.spacing.sm).background(syntax[.codeCanvas].swiftUIColor, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape).task(
            id: Request(language: language, code: code, highlighter: highlight?.id)
        ) {
            let next = await highlight?.highlight(language, code)
            snapshot = Task.isCancelled ? snapshot : next
        }
    }

    private var styled: AttributedString {
        let spans = snapshot.flatMap { snapshot in code.hasPrefix(snapshot.source) ? snapshot.renderingSpans : nil } ?? []
        return spans.reduce(into: AttributedString(code)) { text, span in
            switch Range(span.range, in: text) {
            case let range?:
                text[range].foregroundColor = syntax[span.role].swiftUIColor
                text[range].inlinePresentationIntent = theme.codeTraits[span.role]
            case nil: break
            }
        }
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
