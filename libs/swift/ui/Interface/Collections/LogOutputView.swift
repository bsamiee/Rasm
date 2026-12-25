internal import AppKit
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LogOutputView<ID: Hashable & Sendable>: View {
    private let output: LogOutput<ID>
    private let wrapsLines: Bool

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isSearching = false
    @FocusState private var isQueryFocused: Bool

    public init(_ output: LogOutput<ID>, wrapsLines: Bool = true) {
        self.output = output
        self.wrapsLines = wrapsLines
    }

    public var body: some View {
        let shape = theme.surfaceShape(.control)
        let (axes, edges): (Axis.Set, Edge.Set) = wrapsLines ? (.vertical, .vertical) : ([.horizontal, .vertical], .all)
        let time = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            controls(time)
            ScrollView(axes) {
                LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) { ForEach(output.blocks) { block in LogBlock(block: block, time: time, wrapsLines: wrapsLines) } }.textSelection(.enabled)
                    .font(theme.typography.code).padding(theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading)
            }.overlay {
                output.matchCount == 0
                    ? Text(output.count == 0 ? LocalizedStringResource("Waiting for output…", bundle: .module) : LocalizedStringResource("No matches", bundle: .module)).foregroundStyle(
                        theme.colors.secondary) : nil
            }.scrollEdgeEffectStyle(.soft, for: edges).concentricScrollIndicators(edges: edges).scrollBounceBehavior(.basedOnSize, axes: axes).scrollPosition($position).defaultScrollAnchor(
                .bottom, for: .initialOffset
            ).defaultScrollAnchor(position.isPositionedByUser ? nil : .bottom, for: .sizeChanges).background(theme.colors.canvas, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape)
        }.focusable().focusEffectDisabled().onKeyPress(keys: ["f"], phases: .down) { press in
            isSearching = isSearching || press.heldModifiers == .command
            isQueryFocused = press.heldModifiers == .command
            return press.heldModifiers == .command ? .handled : .ignored
        }
    }

    private func controls(_ time: Date.FormatStyle) -> some View {
        HStack(spacing: theme.spacing.sm) {
            isSearching
                ? TextField(text: Bindable(output).query, prompt: Text(.search)) { Text(.search) }.textFieldStyle(.roundedBorder).focused($isQueryFocused).onExitCommand {
                    output.query = ""
                    isSearching = false
                } : nil
            Text(output.matchCount, format: .number).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).accessibilityLabel(
                Text("\(output.matchCount) lines", bundle: .module))
            Spacer(minLength: 0)
            Group {
                position.isPositionedByUser ? Button(.followOutput, systemImage: "arrow.down.to.line") { position.scrollTo(edge: .bottom) } : nil
                Button(.find, systemImage: "magnifyingglass") { (isSearching, isQueryFocused) = (true, true) }
                Button(LocalizedStringResource("Copy All", bundle: .module), systemImage: "doc.on.doc") {
                    let transcript = output.lines.map { line in (line.timestamp.map { [$0.formatted(time)] } ?? []) + [line.text] }.map { $0.joined(separator: " ") }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(transcript, forType: .string)
                }
            }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(output.count == 0)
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
                Text(verbatim: line.text).fixedSize(horizontal: !wrapsLines, vertical: true)
            }.foregroundStyle(theme.colors[traits.role])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogLine.Level {
    fileprivate var traits: (role: Palette.Role, symbol: String?) {
        switch self {
        case .output: (.primary, nil)
        case .error: (.destructive, "exclamationmark.triangle")
        case .system: (.secondary, nil)
        }
    }
}
