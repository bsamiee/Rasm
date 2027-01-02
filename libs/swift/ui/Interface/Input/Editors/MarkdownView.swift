internal import AppKit
internal import Color
internal import ColorUI
private import Concurrency
private import Containers
public import Foundation
internal import Observation
public import SwiftUI
public import UniformTypeIdentifiers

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
    @Environment(\.editorBehavior.markdownCache) private var cache

    @State private var rendering = MarkdownRendering()

    public init(
        _ source: String, contentType: UTType = .markdown, baseURL: URL? = nil, highlight: CodeHighlighter? = .standard, onToggle: (@MainActor (Range<String.Index>, Bool) -> Void)? = nil,
        @ContentBuilder picture: @escaping (URL, String) -> Picture = { url, description in MarkdownImage(url, description: description) }
    ) {
        request = .init(source: source, baseURL: baseURL, contentType: contentType)
        self.highlight = highlight
        self.onToggle = contentType == .markdown ? onToggle : nil
        self.picture = picture
    }

    public var body: some View {
        let sections = rendering.sections ?? cache.sections.peek(request) ?? []
        let isCurrent = rendering.shown.map { shown in shown.request == request } ?? true
        LazyVStack(alignment: .leading, spacing: theme.spacing.sm) {
            ForEach(sections) { section in
                let style = MarkdownStyle(
                    syntax: palette, highlight: highlight, isCurrent: isCurrent,
                    toggle: { place in onToggle.flatMap { change in box(at: section.offset + place).map { range in { @MainActor (isOn: Bool) in change(range, isOn) } } } }, picture: picture)
                MarkdownNodesView(nodes: section.nodes, spacing: theme.spacing.sm, style: style)
            }
        }.textRole(.reading).foregroundStyle(theme.colors.primary).textSelection(.enabled).environment(\.openURL, isCurrent ? openURL : OpenURLAction { _ in .discarded }).onChange(
            of: request, initial: true
        ) { _, request in rendering.show(request, in: cache) }.onDisappear(perform: rendering.detach)
    }

    private func box(at offset: Int) -> Range<String.Index>? {
        let source = request.source as NSString
        let isBox = rendering.shown?.request == request && offset > 0 && offset + 1 < source.length && ["[ ]", "[x]", "[X]"].contains(source.substring(with: NSRange(location: offset - 1, length: 3)))
        return isBox ? Range(NSRange(location: offset, length: 1), in: request.source) : nil
    }
}

public struct MarkdownImage: View {
    private let url: URL
    private let description: String

    @Environment(\.theme.colors.secondary) private var secondary

    public init(_ url: URL, description: String) { (self.url, self.description) = (url, description) }

    public var body: some View {
        AsyncImage(url: url) { phase in
            switch phase.image {
            case let image?:
                ViewThatFits(in: .horizontal) {
                    image
                    image.resizable().scaledToFit()
                }
            case nil: Text(verbatim: description).foregroundStyle(secondary)
            }
        }.accessibilityLabel(Text(verbatim: description)).accessibilityHidden(description.isEmpty)
    }
}

@MainActor public final class MarkdownCache {
    public nonisolated static let shared = MarkdownCache()

    fileprivate var sections: BoundedCache<MarkdownRendering.Request, [MarkdownSection]>

    fileprivate let pending: Int

    public nonisolated init(capacity: Int = 32, pending: Int = 1) { (sections, self.pending) = (.init(capacity: capacity), max(1, pending)) }
}

@MainActor @Observable final class MarkdownRendering {
    struct Request: Hashable, Sendable {
        let source: String
        let baseURL: URL?
        var contentType: UTType = .markdown

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.contentType == rhs.contentType && lhs.baseURL == rhs.baseURL && lhs.source.hasSameBytes(as: rhs.source) }
    }

    private(set) var shown: (request: Request, sections: [MarkdownSection])?

    @ObservationIgnored private var requested = 0
    @ObservationIgnored private var parsed: (baseURL: URL?, blocks: [MarkdownBlock: [MarkdownNode]])?
    @ObservationIgnored private var worker: Worker<(request: Request, order: Int, cache: MarkdownCache)>?

    var sections: [MarkdownSection]? { shown?.sections }

    func show(_ request: Request, in cache: MarkdownCache = .shared) {
        requested += 1
        switch cache.sections[request] {
        case let held?: shown = (request, held)
        case nil:
            let active =
                worker
                ?? Worker(name: String(reflecting: Self.self), bufferingPolicy: .bufferingNewest(cache.pending)) { [weak self] work in
                    await self?.render(work.request, order: work.order, into: work.cache)
                }
            worker = active
            active.yield((request, requested, cache))
        }
    }

    func detach() {
        requested += 1
        worker.take()?.cancel()
        parsed = nil
    }

    private func render(_ request: Request, order: Int, into cache: MarkdownCache) async {
        let known = parsed.flatMap { parsed in parsed.baseURL == request.baseURL ? parsed.blocks : nil } ?? [:]
        let rendered = await MarkdownSection.sections(of: request.source, contentType: request.contentType, baseURL: request.baseURL, reusing: known)
        switch order {
        case requested where !Task.isCancelled:
            parsed = (request.baseURL, rendered.blocks)
            cache.sections[request] = rendered.sections
            shown = (request, rendered.sections)
        default: return
        }
    }
}

// --- [BLOCKS]

private struct MarkdownStyle<Picture: View> {
    let syntax: ResolvedPalette
    let highlight: CodeHighlighter?
    let isCurrent: Bool
    let toggle: @MainActor (Int) -> (@MainActor (Bool) -> Void)?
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
            MarkdownLine(node: node, picture: style.picture).textRole(metrics.heading(level)).padding(.top, level <= 2 ? theme.spacing.sm : theme.spacing.xs).accessibilityAddTraits(.isHeader)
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

        case .paragraph, .tableCell, .tableHeaderRow, .tableRow, .listItem, nil: MarkdownLine(node: node, picture: style.picture)
        @unknown default: MarkdownLine(node: node, picture: style.picture)
        }
    }

    @ContentBuilder private func marker(of item: MarkdownNode, isOrdered: Bool) -> some View {
        switch (item.task, isOrdered, item.kind?.fields.ordinal) {
        case (let task?, _, _):
            let toggle = task.box.flatMap { style.toggle($0) }
            MarkdownTaskBox(isCompleted: task.isCompleted, title: item.plainText, toggle: toggle).disabled(!style.isCurrent)
        case (nil, true, let ordinal?): Text(verbatim: "\(ordinal).").monospacedDigit()
        case (nil, _, _): Text(verbatim: String(metrics.unorderedListMarker))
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
    @Environment(\.theme.symbols) private var symbols
    let isCompleted: Bool
    let title: String
    let toggle: (@MainActor (Bool) -> Void)?

    @Environment(\.theme.colors) private var colors

    var body: some View {
        switch toggle {
        case let toggle?: Toggle(isOn: Binding(get: { isCompleted }, set: toggle)) { Text(verbatim: title) }.toggleStyle(.checkbox).labelsHidden()
        case nil:
            let state: (symbol: String, color: AdaptiveColor, value: LocalizedStringResource) =
                isCompleted ? (symbols.checked.name, colors.accent, .init("Completed", bundle: .module)) : (symbols.unchecked.name, colors.secondary, .init("Not completed", bundle: .module))
            Image(systemName: state.symbol).foregroundStyle(state.color).accessibilityLabel(Text(verbatim: title)).accessibilityValue(Text(state.value))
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
        let (padding, fill, borderWidth): (CGFloat, SwiftUI.Color, CGFloat) = chrome != .hidden ? (theme.spacing.xs, syntax[.codeCanvas].swiftUIColor, 1) : (0, .clear, 0)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            header == .hidden
                ? nil
                : HStack(spacing: theme.spacing.xs) {
                    request.language.map { language in Text(verbatim: language).textRole(.caption2).foregroundStyle(theme.colors.secondary) }
                    Spacer(minLength: 0)
                    CopyButton(Text(.copyCode), text: request.code).labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle)).actionPresentation(.icon).disabled(!isCurrent)
                }

            ScrollView(.horizontal) {
                Text(styled).accessibilityTextContentType(.sourceCode).textRole(.code).foregroundStyle(syntax[.plain].swiftUIColor).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(padding).background(fill, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape, widthMultiplier: borderWidth).task(id: request) {
            let next: (request: Request, spans: [CodeSyntaxSpan])? = await highlight?.spans(of: request.code, language: request.language).map { spans in (request, spans) }
            colored = Task.isCancelled ? colored : next
        }
    }

    private var styled: AttributedString {
        let spans = colored.flatMap { colored in request.extends(colored.request) ? colored.spans : nil } ?? []
        let base = AttributedString(request.code)
        return spans.compactMap { span in Range(span.range, in: base).map { ($0, span.role) } }.reduce(into: base) { text, entry in
            text[entry.0].foregroundColor = syntax[entry.1].swiftUIColor
            text[entry.0].inlinePresentationIntent = theme.codeTraits[entry.1]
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
        let columns = styles.enumerated().map { index, style in Column(id: index, alignment: style.alignment.traits.horizontal, title: rows.prefix(headers).first?[index]?.text ?? AttributedString()) }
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
                    let row: (role: Typography.Role, traits: AccessibilityTraits, detail: Text?) =
                        cell.row > 0 ? (.reading, [], Text("Row \(cell.row), column \(cell.column.id + 1)", bundle: .module)) : (.headline, .isHeader, nil)
                    MarkdownLine(node: cell.node ?? .empty, picture: picture).frame(maxWidth: .infinity, alignment: Alignment(horizontal: cell.column.alignment, vertical: .top)).textRole(row.role)
                        .accessibilityAddTraits(row.traits).accessibilityCustomContent(AccessibilityCustomContentKey(Text(cell.column.title), id: "column"), row.detail, importance: .high)
                }
            }
        }.scrollBounceBehavior(.basedOnSize, axes: .horizontal).onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { width in
            room = width
        }.padding(surface == nil ? 0 : theme.spacing.xs).surface(surface, in: theme.surfaceShape(.control))
    }
}
