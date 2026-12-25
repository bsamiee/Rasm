public import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LogOutputView<ID: Hashable & Sendable>: View {
    private let output: LogOutput<ID>
    private let wrapsLines: Bool
    private let pasteboard: NSPasteboard.Name?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var position = ScrollPosition(idType: ID.self, edge: .bottom)
    @State private var isSearching = false
    @State private var rest: ID?
    @FocusState private var isQueryFocused: Bool

    public init(_ output: LogOutput<ID>, wrapsLines: Bool = true, pasteboard: NSPasteboard.Name? = .find) {
        self.output = output
        self.wrapsLines = wrapsLines
        self.pasteboard = pasteboard
    }

    public var body: some View {
        let shape = theme.surfaceShape(.control)
        let (axes, edges): (Axis.Set, Edge.Set) = wrapsLines ? (.vertical, .vertical) : ([.horizontal, .vertical], .all)
        let time = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            controls(time)
            ScrollView(axes) {
                LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) { ForEach(output.blocks) { block in LogBlock(block: block, time: time, wrapsLines: wrapsLines) } }.scrollTargetLayout()
                    .textSelection(.enabled).font(theme.typography.code).padding(theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading)
            }.overlay {
                output.matchCount == 0
                    ? Text(output.isEmpty ? LocalizedStringResource("Waiting for output…", bundle: .module) : LocalizedStringResource("No matches", bundle: .module)).foregroundStyle(
                        theme.colors.secondary) : nil
            }.scrollEdgeEffectStyle(.soft, for: edges).concentricScrollIndicators(edges: edges).scrollBounceBehavior(.basedOnSize, axes: axes).scrollPosition($position).defaultScrollAnchor(
                .bottom, for: .initialOffset
            ).defaultScrollAnchor(position.isPositionedByUser ? nil : .bottom, for: .sizeChanges).background(theme.colors.canvas, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape)
                .onScrollPhaseChange { _, phase, context in
                    switch phase == .idle && position.isPositionedByUser && context.geometry.isNear(.bottom, within: 0.01) {
                    case true: position.scrollTo(edge: .bottom)
                    case false: ()
                    }
                }
        }.focusable().focusEffectDisabled().onCommand(#selector(NSResponder.performTextFinderAction(_:)), perform: openSearch).onKeyPress(keys: ["f"], phases: .down) { press in
            switch press.heldModifiers {
            case .command:
                openSearch()
                return .handled
            default: return .ignored
            }
        }
    }

    // --- [SEARCH]

    private func openSearch() { (isSearching, isQueryFocused) = (true, true) }

    private func closeSearch() {
        search("")
        isSearching = false
    }

    private func search(_ text: String) {
        rest = output.query.isEmpty ? position.isPositionedByUser ? position.viewID(type: ID.self) : nil : rest
        output.query = text
        switch (text.isEmpty, rest) {
        case (true, let line?): position.scrollTo(id: line, anchor: .top)
        case (true, nil): position.scrollTo(edge: .bottom)
        case (false, _): ()
        }
    }

    // --- [CONTROLS]

    private func controls(_ time: Date.FormatStyle) -> some View {
        HStack(spacing: theme.spacing.sm) {
            isSearching
                ? SearchField(text: Binding(get: { output.query }, set: search), clearsOnEscape: false).focused($isQueryFocused).onExitCommand(perform: closeSearch).onFieldKey([.return]) { _ in
                    pasteboard?.share(output.query)
                    return true
                } : nil
            Text(output.matchCount, format: .number).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).accessibilityLabel(
                Text("\(output.matchCount) lines", bundle: .module))
            Spacer(minLength: 0)
            let (title, symbol, toggle) = isSearching ? (LocalizedStringResource.dismiss, "xmark", closeSearch) : (.find, "magnifyingglass", openSearch)
            Group {
                Button(title, systemImage: symbol, action: toggle).help(Text(title))
                position.isPositionedByUser ? Button(.followOutput, systemImage: "arrow.down.to.line") { position.scrollTo(edge: .bottom) }.help(Text(.followOutput)) : nil
                Button(LocalizedStringResource("Copy All", bundle: .module), systemImage: "doc.on.doc") {
                    let lines = output.lines
                    Task {
                        let transcript = await lines.transcript(time)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript, forType: .string)
                    }
                }.disabled(output.isEmpty).help(Text("Copy All", bundle: .module))
            }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }
}

private struct LogBlock<ID: Hashable & Sendable>: View, Equatable {
    let block: LogOutput<ID>.Block
    let time: Date.FormatStyle
    let wrapsLines: Bool

    @Environment(\.theme) private var theme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.block == rhs.block && lhs.time == rhs.time && lhs.wrapsLines == rhs.wrapsLines }

    var body: some View {
        ForEach(block.matches) { line in
            let traits = line.level.traits
            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                line.timestamp.map { date in Text(date, format: time).monospacedDigit().foregroundStyle(theme.colors.muted) }
                traits.symbol.map { symbol in Image(systemName: symbol).accessibilityLabel(Text("Error", bundle: .module)) }
                Text(verbatim: line.text).accessibilityTextContentType(.console).fixedSize(horizontal: !wrapsLines, vertical: true)
            }.foregroundStyle(theme.colors[traits.role])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    @concurrent fileprivate func transcript<ID>(_ time: Date.FormatStyle) async -> String where Element == LogLine<ID> {
        map { line in line.timestamp.map { date in "\(date.formatted(time)) \(line.text)" } ?? line.text }.joined(separator: "\n")
    }
}

extension LogLine.Level {
    fileprivate var traits: (role: SolvedColorScheme.Role, symbol: String?) {
        switch self {
        case .output: (.primary, nil)
        case .error: (.destructive, "exclamationmark.triangle")
        case .system: (.secondary, nil)
        }
    }
}
