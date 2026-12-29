public import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LogOutputView<ID: Hashable & Sendable>: View {
    private let output: LogOutput<ID>
    private let wrapsLines: Bool
    private let followDistance: CGFloat
    private let pasteboard: NSPasteboard.Name?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var position = ScrollPosition(idType: ID.self, edge: .bottom)
    @State private var isSearching = false
    @State private var rest: ID?
    @State private var pressed: Int?
    @State private var dragged: Int?
    @State private var rows = LogRows()
    @FocusState private var isQueryFocused: Bool
    @FocusState private var isFocused: Bool
    @Namespace private var column

    public init(_ output: LogOutput<ID>, wrapsLines: Bool = true, pasteboard: NSPasteboard.Name? = .find, followWithin screens: CGFloat = 0.01) {
        self.output = output
        self.wrapsLines = wrapsLines
        self.pasteboard = pasteboard
        followDistance = screens
    }

    private var follows: Bool { !position.isPositionedByUser && position.edge == .bottom }

    public var body: some View {
        let shape = theme.surfaceShape(.control)
        let (axes, edges): (Axis.Set, Edge.Set) = wrapsLines ? (.vertical, .vertical) : ([.horizontal, .vertical], .all)
        let time = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
        let (copySelection, deselect): ((() -> Void)?, (() -> Void)?) = output.selection == nil ? (nil, nil) : ({ copy(output.selectedLines, time) }, { output.deselectAll() })
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            controls(time)
            ScrollView(axes) { lines(time) }.accessibilityRotor(Text(.errors)) {
                ForEach(output.blocks) { block in ForEach(block.errors) { row in AccessibilityRotorEntry(Text(verbatim: row.line.text), id: row.id) { position.scrollTo(id: row.id, anchor: .center) } }
                }
            }.overlay {
                output.matchCount == 0
                    ? Text(output.isEmpty ? LocalizedStringResource("Waiting for output…", bundle: .module) : LocalizedStringResource.noMatches).foregroundStyle(theme.colors.secondary) : nil
            }.scrollEdgeEffectStyle(.soft, for: edges).concentricScrollIndicators(edges: edges).scrollBounceBehavior(.basedOnSize, axes: axes).scrollPosition($position).defaultScrollAnchor(
                .bottom, for: .initialOffset
            ).defaultScrollAnchor(follows ? .bottom : nil, for: .sizeChanges).background(theme.colors.canvas, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape).onScrollPhaseChange {
                _, phase, context in
                switch phase == .idle && !follows && context.geometry.isNear(.bottom, within: followDistance) {
                case true: position.scrollTo(edge: .bottom)
                case false: ()
                }
            }
        }.focusable().focused($isFocused).focusEffectDisabled().offersReload().onCommand(#selector(NSResponder.selectAll(_:)), perform: output.matchCount == 0 ? nil : { output.selectAll() })
            .onCommand(#selector(NSText.copy(_:)), perform: copySelection).onExitCommand(perform: deselect).onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat], action: step).onCommand(
                #selector(NSResponder.performTextFinderAction(_:)), perform: openSearch
            ).onKeyPress(keys: ["f"], phases: .down) { press in
                switch press.heldModifiers {
                case .command:
                    openSearch()
                    return .handled
                default: return .ignored
                }
            }
    }

    // --- [LINES]

    private func lines(_ time: Date.FormatStyle) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(output.blocks) { block in LogBlock(block: block, selected: output.selection?.rows.clamped(to: block.numbers), time: time, wrapsLines: wrapsLines, rows: rows, column: column) }
        }.scrollTargetLayout().textSelection(.enabled).font(theme.typography.code).padding(theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect).simultaneousGesture(
            click
        ).pointerDrag(Drag.Configuration(isCancellableByScrollGesture: false, allowsSimultaneousRecognition: true), coordinateSpace: .named(column), onTransition: drag).coordinateSpace(.named(column))
    }

    private var click: some Gesture {
        let tap = SpatialTapGesture(coordinateSpace: .named(column))
        return tap.modifiers(.shift).exclusively(before: tap).onEnded { tap in
            switch tap {
            case .first(let extending):
                let line = rows.number(at: extending.location.y)
                select(from: pressed ?? line, to: line)
            case .second(let single):
                pressed = rows.number(at: single.location.y)
                output.deselectAll()
            }
        }
    }

    private func drag(_ transition: Drag.Transition) {
        let lines = transition.sample.flatMap { sample in rows.number(at: sample.location.y).map { end in (start: dragged ?? rows.number(at: sample.startLocation.y) ?? end, end: end) } }
        dragged = transition.phase == .active ? lines?.start : nil
        switch (transition.phase, lines) {
        case (.active, let lines?), (.ended, let lines?):
            pressed = lines.start
            select(from: lines.start, to: lines.start == lines.end ? nil : lines.end)
        case (.idle, _), (.pending, _), (.cancelled, _), (_, nil): ()
        }
    }

    private func select(from anchor: Int?, to focus: Int?) {
        switch (anchor, focus) {
        case (let anchor?, let focus?):
            output.select(from: anchor, to: focus)
            isFocused = true
        case (nil, _), (_, nil): output.deselectAll()
        }
    }

    private func step(_ press: KeyPress) -> KeyPress.Result {
        switch output.selection != nil && press.heldModifiers.subtracting(.shift).isEmpty {
        case true:
            let line = output.stepSelection(by: press.key == .upArrow ? -1 : 1, extending: press.heldModifiers == .shift)
            position = line.map { line in ScrollPosition(id: line) } ?? position
            return .handled
        case false: return .ignored
        }
    }

    // --- [SEARCH]

    private func openSearch() { (isSearching, isQueryFocused) = (true, true) }

    private func closeSearch() {
        search("")
        isSearching = false
    }

    private func search(_ text: String) {
        rest = output.query.isEmpty ? follows ? nil : position.viewID(type: ID.self) : rest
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
            let (copied, lines): (LocalizedStringResource, KeyPath<LogOutput<ID>, [LogLine<ID>]>) =
                output.selection == nil ? (LocalizedStringResource.copyAll, \.lines) : (LocalizedStringResource.copy, \.selectedLines)
            let (title, symbol, toggle) = isSearching ? (LocalizedStringResource.dismiss, "xmark", closeSearch) : (.find, "magnifyingglass", openSearch)
            Group {
                Button(title, systemImage: symbol, action: toggle).help(Text(title))
                follows ? nil : Button(.followOutput, systemImage: "arrow.down.to.line") { position.scrollTo(edge: .bottom) }.help(Text(.followOutput))
                Button(copied, systemImage: "doc.on.doc") { copy(output[keyPath: lines], time) }.disabled(output.isEmpty).help(Text(copied))
            }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private func copy(_ lines: [LogLine<ID>], _ time: Date.FormatStyle) {
        Task {
            let transcript = await lines.transcript(time)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(transcript, forType: .string)
        }
    }
}

@MainActor private final class LogRows {
    var frames: [Int: CGRect] = [:]

    func number(at height: CGFloat) -> Int? {
        frames.min { first, second in max(first.value.minY - height, height - first.value.maxY) < max(second.value.minY - height, height - second.value.maxY) }?.key
    }
}

private struct LogBlock<ID: Hashable & Sendable>: View, Equatable {
    let block: LogOutput<ID>.Block
    let selected: Range<Int>?
    let time: Date.FormatStyle
    let wrapsLines: Bool
    let rows: LogRows
    let column: Namespace.ID

    @Environment(\.theme) private var theme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.block == rhs.block && lhs.selected == rhs.selected && lhs.time == rhs.time && lhs.wrapsLines == rhs.wrapsLines }

    var body: some View {
        ForEach(block.matches) { row in
            let line = row.line
            let traits = line.level.traits
            let (fill, selection): (SwiftUI.Color, AccessibilityTraits) = selected?.contains(row.number) == true ? (theme.colors[.selected].swiftUIColor, .isSelected) : (.clear, [])
            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                line.timestamp.map { date in Text(date, format: time).monospacedDigit().foregroundStyle(theme.colors.muted) }
                traits.symbol.map { symbol in Image(systemName: symbol).accessibilityLabel(Text(.error)) }
                Text(verbatim: line.text).accessibilityTextContentType(.console).fixedSize(horizontal: !wrapsLines, vertical: true)
            }.foregroundStyle(theme.colors[traits.role]).padding(.vertical, theme.spacing.xxs / 2).frame(maxWidth: .infinity, alignment: .leading).background(fill).accessibilityAddTraits(selection)
                .onGeometryChange(for: CGRect.self) { [column] proxy in
                    proxy.frame(in: .named(column))
                } action: { frame in
                    rows.frames[row.number] = frame
                }.onDisappear { rows.frames[row.number] = nil }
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
