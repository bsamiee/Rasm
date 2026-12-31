internal import AppKit
internal import Color
internal import ColorUI
private import Concurrency
private import Containers
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DOCUMENT]

public struct MarkdownView<Picture: View>: View {
    private let request: MarkdownRendering.Request
    private let highlight: CodeHighlighter?
    private let onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)?
    private let picture: (URL, String) -> Picture

    @Environment(\.theme) private var theme
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.openURL) private var openURL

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
        let isCurrent = rendering.shown.map { shown in shown.request == request } ?? true
        LazyVStack(alignment: .leading, spacing: theme.spacing.sm) {
            ForEach(sections) { section in
                let toggle: @MainActor (Int, Bool) -> Void = { place, isOn in box(at: section.offset + place).map { range in onToggle?(range, isOn) } }
                let style = MarkdownStyle(syntax: palette, highlight: highlight, isCurrent: isCurrent, toggle: onToggle == nil ? nil : toggle, picture: picture)
                MarkdownNodesView(nodes: section.nodes, spacing: theme.spacing.sm, style: style)
            }
        }.textRole(.reading).foregroundStyle(theme.colors.primary).textSelection(.enabled).environment(\.openURL, isCurrent ? openURL : OpenURLAction { _ in .discarded }).onChange(of: request) {
            _, request in rendering.show(request)
        }.onAppear { rendering.show(request) }.onDisappear(perform: rendering.detach)
    }

    private func box(at offset: Int) -> Range<String.Index>? {
        let source = request.source as NSString
        let isBox = rendering.shown?.request == request && offset > 0 && offset + 1 < source.length && ["[ ]", "[x]", "[X]"].contains(source.substring(with: NSRange(location: offset - 1, length: 3)))
        return isBox ? Range(NSRange(location: offset, length: 1), in: request.source) : nil
    }
}

extension MarkdownView where Picture == MarkdownImage {
    public init(_ source: String, baseURL: URL? = nil, highlight: CodeHighlighter? = .standard, onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)? = nil) {
        self.init(source, baseURL: baseURL, highlight: highlight, onToggle: onToggle) { url, description in MarkdownImage(url, description: description) }
    }
}

public struct MarkdownImage: View {
    private let url: URL
    private let description: String

    @Environment(\.theme.colors.secondary) private var secondary

    public init(_ url: URL, description: String) { (self.url, self.description) = (url, description) }

    public var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                ViewThatFits(in: .horizontal) {
                    image
                    image.resizable().scaledToFit()
                }
            default: Text(verbatim: description).foregroundStyle(secondary)
            }
        }.accessibilityLabel(Text(verbatim: description)).accessibilityHidden(description.isEmpty)
    }
}

@MainActor @Observable final class MarkdownRendering {
    struct Request: Hashable, Sendable {
        let source: String
        let baseURL: URL?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.baseURL == rhs.baseURL && lhs.source.hasSameBytes(as: rhs.source) }
    }

    private static var cache = BoundedCache<Request, [MarkdownSection]>(capacity: 32)

    private(set) var shown: (request: Request, sections: [MarkdownSection], order: Int)?

    @ObservationIgnored private var requested: (baseURL: URL?, order: Int) = (nil, 0)
    @ObservationIgnored private var parsed: (baseURL: URL?, blocks: [MarkdownBlock: [MarkdownNode]])?
    @ObservationIgnored private var worker: Worker<(request: Request, order: Int)>?

    var sections: [MarkdownSection]? { shown?.sections }

    static func cached(_ request: Request) -> [MarkdownSection]? { cache.peek(request) }

    func show(_ request: Request) {
        requested = (request.baseURL, requested.order + 1)
        switch Self.cache[request] {
        case let held?: shown = (request, held, requested.order)
        case nil:
            let active = worker ?? Worker(name: "Markdown", bufferingPolicy: .bufferingNewest(1)) { [weak self] work in await self?.render(work.request, order: work.order) }
            worker = active
            active.yield((request, requested.order))
        }
    }

    func detach() {
        worker.take()?.cancel()
        parsed = nil
    }

    private func render(_ request: Request, order: Int) async {
        let known = parsed.flatMap { parsed in parsed.baseURL == request.baseURL ? parsed.blocks : nil } ?? [:]
        let rendered = await MarkdownSection.sections(of: request.source, baseURL: request.baseURL, reusing: known)
        (Task.isCancelled || request.baseURL != requested.baseURL ? nil : rendered).map { sections, blocks in
            parsed = (request.baseURL, blocks)
            Self.cache[request] = sections
            shown = order > shown?.order ?? 0 ? (request, sections, order) : shown
        }
    }
}

// --- [BLOCKS]

private struct MarkdownStyle<Picture: View> {
    let syntax: ResolvedPalette
    let highlight: CodeHighlighter?
    let isCurrent: Bool
    let toggle: (@MainActor (Int, Bool) -> Void)?
    let picture: (URL, String) -> Picture
}

private struct MarkdownNodesView<Picture: View>: View {
    let nodes: [MarkdownNode]
    let spacing: CGFloat
    let style: MarkdownStyle<Picture>

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics
    @Environment(\.fontResolutionContext) private var context

    var body: some View { LazyVStack(alignment: .leading, spacing: spacing) { ForEach(nodes) { node in content(node) } } }

    @ContentBuilder private func content(_ node: MarkdownNode) -> some View {
        switch node.kind {
        case .header(let level):
            MarkdownLine(node: node, picture: style.picture).textRole(.heading(level)).padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs).accessibilityAddTraits(.isHeader)
                .accessibilityHeading(AccessibilityHeadingLevel(rawValue: UInt(clamping: level)) ?? .unspecified)

        case .codeBlock(let language):
            let code = String(node.text.characters.dropLast(node.text.characters.last == "\n" ? 1 : 0))
            MarkdownCodeBlockView(request: .init(language: language, code: code, highlighter: style.highlight?.id), syntax: style.syntax, highlight: style.highlight, isCurrent: style.isCurrent)

        case .blockQuote:
            HStack(alignment: .top, spacing: theme.spacing.sm) {
                Capsule().fill(theme.colors.accent).frame(width: metrics.blockquoteBarWidth)
                Self(nodes: node.children, spacing: theme.spacing.xs, style: style).foregroundStyle(theme.colors.secondary)
            }.padding(.vertical, theme.spacing.xxs)

        case .orderedList, .unorderedList:
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(node.children) { item in
                    HStack(alignment: .firstTextBaseline, spacing: theme.spacing.xs) {
                        marker(of: item, isOrdered: node.kind == .orderedList).textRole(.callout).foregroundStyle(theme.colors.secondary)
                        Self(nodes: item.children, spacing: theme.spacing.xxs, style: style)
                    }
                }
            }.padding(.leading, theme.spacing.sm)

        case .thematicBreak: Divider()

        case .table(let columns): MarkdownTableView(MarkdownTable(node, columns: columns, typography: theme.typography, context: context), picture: style.picture)

        default: MarkdownLine(node: node, picture: style.picture)
        }
    }

    @ContentBuilder private func marker(of item: MarkdownNode, isOrdered: Bool) -> some View {
        switch (item.task, isOrdered, item.kind) {
        case (let task?, _, _):
            let toggle = task.box.flatMap { box in style.toggle.map { toggle in { @MainActor isOn in toggle(box, isOn) } } }
            MarkdownTaskBox(isCompleted: task.isCompleted, title: item.plainText, toggle: toggle).disabled(!style.isCurrent)
        case (nil, true, .listItem(let ordinal)): Text(verbatim: "\(ordinal).").monospacedDigit()
        default: Text(verbatim: "•")
        }
    }
}

private struct MarkdownLine<Picture: View>: View {
    let node: MarkdownNode
    let picture: (URL, String) -> Picture

    @Environment(\.theme.spacing.xs) private var spacing

    var body: some View {
        switch node.children.first {
        case nil: Text(node.text)
        case .some:
            FlowLayout(spacing: spacing, lineSpacing: spacing) {
                ForEach(node.children) { part in
                    switch part.picture {
                    case let url?: picture(url, String(part.text.characters))
                    case nil: Text(part.text)
                    }
                }
            }
        }
    }
}

private struct MarkdownTaskBox: View {
    let isCompleted: Bool
    let title: String
    let toggle: (@MainActor (Bool) -> Void)?

    @Environment(\.theme.colors) private var colors

    var body: some View {
        switch toggle {
        case let toggle?: Toggle(isOn: Binding(get: { isCompleted }, set: toggle)) { Text(verbatim: title) }.toggleStyle(.checkbox).labelsHidden()
        case nil:
            Image(systemName: isCompleted ? "checkmark.square.fill" : "square").foregroundStyle(isCompleted ? colors.accent : colors.secondary).accessibilityLabel(Text(verbatim: title))
                .accessibilityValue(Text(isCompleted ? "Completed" : "Not completed", bundle: .module))
        }
    }
}

private struct MarkdownCodeBlockView: View {
    struct Request: Equatable {
        let language: String?
        let code: String
        let highlighter: CodeHighlighter.ID?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.language == rhs.language && lhs.highlighter == rhs.highlighter && lhs.code.hasSameBytes(as: rhs.code) }

        func extends(_ earlier: Self) -> Bool { language == earlier.language && highlighter == earlier.highlighter && code.utf8.starts(with: earlier.code.utf8) }
    }

    let request: Request
    let syntax: ResolvedPalette
    let highlight: CodeHighlighter?
    let isCurrent: Bool

    @Environment(\.theme) private var theme
    @Environment(\.editorBehavior.codeBlockHeader) private var header
    @Environment(\.editorBehavior.codeBlockChrome) private var chrome

    @State private var colored: (request: Request, spans: [CodeSyntaxSpan])?

    var body: some View {
        let shape = theme.surfaceShape(.control)
        let decorated = chrome != .hidden

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch header {
            case .hidden: EmptyView()
            case .visible, .automatic:
                HStack(spacing: theme.spacing.xs) {
                    request.language.map { language in Text(verbatim: language).textRole(.caption2).foregroundStyle(theme.colors.secondary) }
                    Spacer(minLength: 0)
                    CopyButton(Text(.copyCode), text: request.code).labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle)).actionPresentation(.icon).disabled(!isCurrent)
                }
            }

            ScrollView(.horizontal) {
                Text(styled).accessibilityTextContentType(.sourceCode).textRole(.code).foregroundStyle(syntax[.plain].swiftUIColor).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(decorated ? theme.spacing.xs : 0).background(decorated ? syntax[.codeCanvas].swiftUIColor : .clear, in: shape).hairlineBorder(
            theme.colors.borderSubtle, in: shape, widthMultiplier: decorated ? 1 : 0
        ).task(id: request) {
            let next: (request: Request, spans: [CodeSyntaxSpan])? = await highlight?.spans(of: request.code, language: request.language).map { spans in (request, spans) }
            colored = Task.isCancelled ? colored : next
        }
    }

    private var styled: AttributedString {
        let spans = colored.flatMap { colored in request.extends(colored.request) ? colored.spans : nil } ?? []
        return spans.reduce(into: AttributedString(request.code)) { text, span in
            Range(span.range, in: text).map { range in
                text[range].foregroundColor = syntax[span.role].swiftUIColor
                text[range].inlinePresentationIntent = theme.codeTraits[span.role]
            }
        }
    }
}

// --- [TABLES]

private struct MarkdownTable {
    struct Column: Identifiable {
        let id: Int
        let alignment: HorizontalAlignment
        let title: AttributedString
    }

    struct Cell: Identifiable {
        let id: Int
        let row: Int
        let column: Column
        let node: MarkdownNode?
    }

    let least: [CGFloat]
    let cells: [Cell]

    @MainActor init(_ node: MarkdownNode, columns styles: [PresentationIntent.TableColumn], typography: Typography, context: Font.Context) {
        let rows = node.children.map(\.cells)
        let headers = node.children.prefix { row in row.kind == .tableHeaderRow }.count
        let columns = styles.enumerated().map { index, style in Column(id: index, alignment: style.alignment.horizontal, title: rows.prefix(headers).first?[index]?.text ?? AttributedString()) }
        cells = rows.enumerated().flatMap { row, line in columns.map { column in Cell(id: row * columns.count + column.id, row: row + 1 - headers, column: column, node: line[column.id]) } }
        least = columns.map { column in
            rows.enumerated().compactMap { row, cells in cells[column.id].map { cell in Self.minimum(cell.text, role: row < headers ? .headline : .reading, typography: typography, context: context) }
            }.max() ?? 0
        }
    }

    @MainActor private static func minimum(_ text: AttributedString, role: Typography.Role, typography: Typography, context: Font.Context) -> CGFloat {
        let words = NSMutableAttributedString(string: "")
        let base = typography.font(for: role)
        let tracking = CGFloat(typography.styles[role]?.tracking ?? 0) * base.resolve(in: context).pointSize
        text.runs.forEach { run in
            let font = base.formatted(run.inlinePresentationIntent ?? []).resolve(in: context).ctFont as NSFont
            let split = String(text[run.range].characters.map { character in character.isWhitespace ? "\n" : character })
            words.append(NSAttributedString(string: split, attributes: [.font: font, .tracking: tracking]))
        }
        return words.size().width.rounded(.up)
    }
}

private struct MarkdownTableView<Picture: View>: View {
    let table: MarkdownTable
    let picture: (URL, String) -> Picture

    @Environment(\.theme) private var theme
    @Environment(\.editorBehavior.tableSurface) private var surface

    @State private var room = CGFloat.infinity

    init(_ table: MarkdownTable, picture: @escaping (URL, String) -> Picture) { (self.table, self.picture) = (table, picture) }

    var body: some View {
        ScrollView(.horizontal) {
            MarkdownTableLayout(least: table.least, room: room, spacing: CGSize(width: theme.spacing.md, height: theme.spacing.xs)) {
                Divider()
                ForEach(table.cells) { cell in
                    MarkdownLine(node: cell.node ?? .empty, picture: picture).frame(maxWidth: .infinity, alignment: Alignment(horizontal: cell.column.alignment, vertical: .top)).textRole(
                        cell.row > 0 ? .reading : .headline
                    ).accessibilityAddTraits(cell.row > 0 ? [] : .isHeader).accessibilityCustomContent(
                        AccessibilityCustomContentKey(Text(cell.column.title), id: "column"), cell.row > 0 ? Text("Row \(cell.row), column \(cell.column.id + 1)", bundle: .module) : nil,
                        importance: .high)
                }
            }
        }.scrollBounceBehavior(.basedOnSize, axes: .horizontal).onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            room = width
        }.padding(surface == nil ? 0 : theme.spacing.xs).surface(surface, in: theme.surfaceShape(.control))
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
