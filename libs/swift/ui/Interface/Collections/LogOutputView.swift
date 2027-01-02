public import AppKit
internal import AsyncAlgorithms
private import CasePathsCore
internal import Color
internal import Concurrency
internal import DequeModule
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LogOutputView<ID: Hashable & Sendable>: View {
    private let console: LogConsole<ID>

    public init(_ output: LogOutput<ID>, wrapsLines: Bool = true, pasteboard: NSPasteboard.Name? = .find, followWithin screens: CGFloat = 0.01, showsControls: Bool = true, showsFrame: Bool = true) {
        console = LogConsole(output: output, wrapsLines: wrapsLines, followDistance: screens.nonnegativeFinite ?? 0, pasteboard: pasteboard, showsControls: showsControls, showsFrame: showsFrame)
    }

    public var body: some View { console.id(ObjectIdentifier(console.output)) }
}

public struct LogTable<Source: AsyncSequence & Sendable, Row: Identifiable, Controls: View, Columns: TableColumnContent<Row, Never>, Detail: View>: View
where Source.Element: Sendable, Source.Failure == Never {
    private struct Feed: Equatable {
        let id: UUID
        let capacity: Int
        let interval: Duration
    }

    @Environment(\.theme.spacing) private var spacing
    @Environment(\.theme.symbols) private var symbols
    @State private var log = LogBuffer<Row>()
    @State private var subscription: UUID? = UUID()

    private let capacity: Int
    private let interval: Duration
    private let empty: Text
    private let lineLimit: Int?
    private let showsControls: Bool
    private let stream: @MainActor (Int) -> Source
    private let rows: @MainActor ([Source.Element]) -> [Row]
    private let includes: @MainActor (Row) -> Bool
    private let controls: Controls
    private let columns: @MainActor () -> Columns
    private let detail: @MainActor (Row) -> Detail

    public init(
        capacity: Int, interval: Duration, empty: Text, lineLimit: Int? = 1, showsControls: Bool = true, stream: @escaping @MainActor (Int) -> Source,
        rows: @escaping @MainActor ([Source.Element]) -> [Row], including: @escaping @MainActor (Row) -> Bool = { _ in true }, @ContentBuilder controls: () -> Controls = { EmptyView() },
        @TableColumnBuilder<Row, Never> columns: @escaping @MainActor () -> Columns, @ContentBuilder detail: @escaping @MainActor (Row) -> Detail
    ) {
        (self.capacity, self.interval, self.empty, self.stream, self.rows) = (max(1, capacity), interval, empty, stream, rows)
        (self.lineLimit, self.showsControls) = (lineLimit, showsControls)
        (includes, self.controls, self.columns, self.detail) = (including, controls(), columns, detail)
    }

    public init(
        capacity: Int, interval: Duration, empty: Text, lineLimit: Int? = 1, showsControls: Bool = true, stream: @escaping @MainActor (Int) -> Source,
        rows: @escaping @MainActor ([Source.Element]) -> [Row], including: @escaping @MainActor (Row) -> Bool = { _ in true }, @ContentBuilder controls: () -> Controls = { EmptyView() },
        @TableColumnBuilder<Row, Never> columns: @escaping @MainActor () -> Columns
    ) where Detail == EmptyView {
        self.init(
            capacity: capacity, interval: interval, empty: empty, lineLimit: lineLimit, showsControls: showsControls, stream: stream, rows: rows, including: including, controls: controls,
            columns: columns, detail: { _ in EmptyView() })
    }

    public var body: some View {
        let feed = subscription.map { Feed(id: $0, capacity: capacity, interval: interval) }
        let visible: [Row] = log.rows.filter(includes)
        let (toggle, symbol, notice, next): (Text, SystemSymbol, Text, UUID?) =
            feed == nil ? (Text("Resume", bundle: .module), symbols.play, Text("Paused", bundle: .module), UUID()) : (Text("Pause", bundle: .module), symbols.pause, empty, nil)
        let clear = Text("Clear", bundle: .module)
        VStack(alignment: .leading, spacing: spacing.item) {
            HStack {
                controls
                Spacer()
                showsControls
                    ? Group {
                        Button {
                            subscription = next
                        } label: {
                            Label {
                                toggle
                            } icon: {
                                symbol.resolved.image
                            }
                        }.help(toggle)
                        Button {
                            log.clear()
                            subscription = feed.map { _ in UUID() }
                        } label: {
                            Label {
                                clear
                            } icon: {
                                symbols.delete.resolved.image
                            }
                        }.help(clear)
                    }.labelStyle(.iconOnly) : nil
            }
            Table(visible, selection: $log.selection, columns: columns).lineLimit(lineLimit).overlay { visible.isEmpty ? notice.foregroundStyle(.theme(.secondary)).allowsHitTesting(false) : nil }
            log.selection.flatMap { selected in visible.first { $0.id == selected } }.map(detail)
        }.task(id: feed) {
            await feed.map { stream($0.capacity).chunks(ofCount: $0.capacity, or: .repeating(every: max(.nanoseconds(1), $0.interval))) }?.forEach { batch in
                log.receive(Task.isCancelled || subscription != feed?.id ? [] : rows(batch), capacity: capacity)
            }
        }.onDisappear { log.clear() }
    }
}

private struct LogConsole<ID: Hashable & Sendable>: View {
    private enum Place {
        case bottom
        case travelling
        case held
    }

    private static var bottom: ScrollPosition { ScrollPosition(idType: Int.self, edge: .bottom) }

    let output: LogOutput<ID>
    let wrapsLines: Bool
    let followDistance: CGFloat
    let pasteboard: NSPasteboard.Name?
    let showsControls: Bool
    let showsFrame: Bool

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    @State private var position = Self.bottom
    @State private var place = Place.bottom
    @State private var isSearching = false
    @State private var rest: (place: Place, row: Int?)?
    @State private var pressed: Int?
    @State private var dragged: Int?
    @State private var copying: TranscriptCopy<ID>?
    @State private var rows = LogRows()

    @FocusState private var isQueryFocused: Bool
    @FocusState private var isFocused: Bool

    @Namespace private var column

    // --- [RENDERING]

    var body: some View {
        let shape = theme.surfaceShape(.control)
        let (axes, edges): (Axis.Set, Edge.Set) = wrapsLines ? (.vertical, .vertical) : ([.horizontal, .vertical], .all)
        let time = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
        let isSelecting = !isQueryFocused && output.transcript.selection != nil
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            showsControls || isSearching ? controls(time) : nil
            ScrollView(axes) { lines(time) }.accessibilityRotor(Text(.errors)) {
                ForEach(output.transcript.blockIDs, id: \.self) { id in
                    ForEach(output.transcript[block: id]?.errors ?? []) { row in AccessibilityRotorEntry(Text(verbatim: row.line.text), id: row.id) { jump(to: row.id, anchor: .center) } }
                }
            }.overlay {
                output.matchCount == 0
                    ? Text(output.isEmpty ? LocalizedStringResource("Waiting for output…", bundle: .module) : LocalizedStringResource.noMatches).foregroundStyle(theme.colors.secondary) : nil
            }.scrollEdgeEffectStyle(.soft, for: edges).concentricScrollIndicators(edges: edges).scrollBounceBehavior(.basedOnSize, axes: axes).scrollPosition($position).defaultScrollAnchor(
                .bottom, for: .initialOffset
            ).defaultScrollAnchor(place == .bottom ? .bottom : nil, for: .sizeChanges).background {
                showsFrame ? shape.fill(theme.colors.canvas).hairlineBorder(theme.colors.borderSubtle, in: shape) : nil
            }.onScrollPhaseChange { _, phase, context in
                place =
                    switch (phase, place) {
                    case (.interacting, _): .travelling
                    case (.idle, .travelling): context.geometry.isNear(.bottom, within: followDistance) ? .bottom : .held
                    default: place
                    }
            }.onChange(of: place) { _, place in position = place == .bottom ? Self.bottom : position }
        }.focusable().focused($isFocused).focusEffectDisabled().offersReload().onCommand(
            #selector(NSResponder.selectAll(_:)), perform: isQueryFocused || output.matchCount == 0 ? nil : { output.selectAll() }
        ).onCommand(#selector(NSText.copy(_:)), perform: isSelecting ? { copy(output.selectedRows, time) } : nil).onExitCommand(perform: isSelecting ? { output.deselectAll() } : nil).onFieldKey(
            [.upArrow, .downArrow], perform: step
        ).onFindCommand(perform: openSearch).onChange(of: output.isEmpty) { _, empty in rest = empty ? nil : rest }.task(id: copying?.id) { [copying] in await deliver(copying) }.onDisappear {
            copying = nil
        }
    }

    private func controls(_ time: Date.FormatStyle) -> some View {
        HStack(spacing: theme.spacing.sm) {
            isSearching
                ? SearchField(text: Binding(get: { output.query }, set: search), clearsOnEscape: false).focused($isQueryFocused).onExitCommand(perform: closeSearch).onFieldKey([.return]) { _ in
                    pasteboard?.share(output.query)
                    return true
                } : nil
            Text(output.matchCount, format: .number).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).accessibilityLabel(
                Text("^[\(output.matchCount) line](inflect: true)", bundle: .module))
            Spacer(minLength: 0)
            let copied: LocalizedStringResource = output.transcript.selection == nil ? .copyAll : .copy
            let (title, symbol, toggle) = isSearching ? (LocalizedStringResource.dismiss, theme.symbols.close, closeSearch) : (.find, theme.symbols.search, openSearch)
            Group {
                Button(title, systemImage: symbol.name, action: toggle).help(Text(title))
                place == .bottom ? nil : Button(.followOutput, systemImage: theme.symbols.follow.name) { place = .bottom }.help(Text(.followOutput))
                Button(copied, systemImage: theme.symbols.copy.name) { copy(output.transcript.selection == nil ? output.transcript.blocks.map(\.lines) : output.selectedRows, time) }.disabled(
                    output.isEmpty
                ).help(Text(copied))
            }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    // --- [LINES]

    private var click: some Gesture {
        let tap = SpatialTapGesture(coordinateSpace: .named(column))
        return tap.modifiers(.shift).exclusively(before: tap).onEnded { tap in
            switch tap {
            case .first(let extending):
                let line = line(at: extending.location.y)
                select(from: pressed.flatMap { isShown($0) ? $0 : nil } ?? line, to: line)
            case .second(let single):
                pressed = line(at: single.location.y)
                output.deselectAll()
            }
        }
    }

    private func lines(_ time: Date.FormatStyle) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(output.transcript.blockIDs, id: \.self) { id in
                output.transcript[block: id].map { block in
                    LogBlock(block: block, selected: output.transcript.selection?.rows.clamped(to: block.numbers), time: time, wrapsLines: wrapsLines, rows: rows, column: column).equatable()
                }
            }
        }.scrollTargetLayout().textSelection(.enabled).font(theme.typography.code).padding(theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect).simultaneousGesture(
            click
        ).pointerDrag(Drag.Configuration(isCancellableByScrollGesture: false, allowsSimultaneousRecognition: true), coordinateSpace: .named(column), onTransition: drag).coordinateSpace(.named(column))
    }

    private func line(at height: CGFloat) -> Int? { rows.number(at: height, where: isShown) }

    private func isShown(_ number: Int) -> Bool { output.transcript.row(from: number)?.number == number }

    private func jump(to row: Int, anchor: UnitPoint? = nil) { (place, position) = (.held, ScrollPosition(id: row, anchor: anchor)) }

    private func drag(_ transition: Drag.Transition) {
        let lines = transition.sample.flatMap { sample in line(at: sample.location.y).map { end in (start: dragged ?? line(at: sample.startLocation.y) ?? end, end: end) } }
        let isDragging = transition.phase == .active
        let marked = lines.flatMap { lines in (isDragging || transition.phase == .ended) && isShown(lines.start) ? lines : nil }
        (dragged, pressed) = (isDragging ? lines?.start ?? dragged : nil, marked?.start ?? pressed)
        select(from: marked?.start, to: marked.flatMap { lines in lines.start == lines.end ? nil : lines.end }, isMarked: marked != nil)
    }

    private func select(from anchor: Int?, to focus: Int?, isMarked: Bool = true) {
        let next = anchor.flatMap { anchor in focus.map { focus in LogOutput<ID>.Selection(anchor: anchor, focus: focus) } }
        output.select(isMarked ? next : output.transcript.selection)
        (place, isFocused) = next == nil ? (place, isFocused) : (.held, true)
    }

    private func step(_ press: KeyPress) -> Bool {
        let isStepping = !isQueryFocused && output.transcript.selection != nil && press.heldModifiers.isSubset(of: .shift)
        let row = isStepping ? output.stepSelection(by: press.key == .upArrow ? -1 : 1, extending: press.heldModifiers == .shift) : nil
        (place, position) = row.map { row in (.held, ScrollPosition(id: row)) } ?? (place, position)
        return isStepping
    }

    // --- [SEARCH]

    private func openSearch() { (isSearching, isQueryFocused) = (true, true) }

    private func closeSearch() {
        search("")
        isSearching = false
    }

    private func search(_ text: String) {
        rest = output.query.isEmpty ? (place, position.viewID(type: Int.self)) : rest
        output.query = text
        let resumed = text.isEmpty ? rest.take() : nil
        let row = resumed?.place == .bottom ? nil : resumed?.row.flatMap(output.transcript.row(from:))
        place = resumed.map { resumed in row == nil ? .bottom : resumed.place } ?? place
        position = row.map { row in ScrollPosition(id: row.id, anchor: .top) } ?? position
    }

    // --- [COPYING]

    private func copy(_ rows: [[LogOutput<ID>.Row]], _ time: Date.FormatStyle) { copying = TranscriptCopy(rows, time: time) }

    private func deliver(_ copy: TranscriptCopy<ID>?) async {
        let text = await copy?.text()
        let isCurrent = !Task.isCancelled && copying?.id == copy?.id
        copying = isCurrent ? nil : copying
        copy?.write(isCurrent ? text : nil)
    }
}

struct TranscriptCopy<ID: Hashable & Sendable>: Identifiable, Sendable {
    let id = UUID()
    private let rows: [[LogOutput<ID>.Row]]
    private let time: Date.FormatStyle
    private let board: NSPasteboard.Name
    private let revision: Int

    @MainActor init(_ rows: [[LogOutput<ID>.Row]], time: Date.FormatStyle, onto board: NSPasteboard.Name = .general) {
        (self.rows, self.time, self.board) = (rows, time, board)
        revision = NSPasteboard(name: board).changeCount
    }

    @concurrent func text() async -> String {
        rows.lazy.prefix { _ in !Task.isCancelled }.joined().map { row in row.line.timestamp.map { date in "\(date.formatted(time)) \(row.line.text)" } ?? row.line.text }.joined(separator: "\n")
    }

    @discardableResult @MainActor func write(_ text: String?) -> Bool {
        let board = NSPasteboard(name: board)
        return text.map { text in board.changeCount == revision && board.replaceText(text) != nil } ?? false
    }
}

@MainActor private final class LogRows {
    var frames: [Int: CGRect] = [:]

    func number(at height: CGFloat, where isShown: @escaping @MainActor (Int) -> Bool) -> Int? {
        frames.lazy.filter { number, _ in isShown(number) }.min { first, second in
            max(first.value.minY - height, height - first.value.maxY) < max(second.value.minY - height, height - second.value.maxY)
        }?.key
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

    var body: some View {
        ForEach(block.matches) { row in
            let line = row.line
            let traits = line.level.traits(theme.symbols)
            let (fill, selection): (SwiftUI.Color, AccessibilityTraits) = selected?.contains(row.number) == true ? (theme.colors[.selected].swiftUIColor, .isSelected) : (.clear, [])
            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                line.timestamp.map { date in Text(date, format: time).monospacedDigit().foregroundStyle(theme.colors.muted) }
                traits.symbol.map { symbol in symbol.resolved.image.accessibilityLabel(Text(.error)) }
                Text(verbatim: line.text).accessibilityTextContentType(.console).fixedSize(horizontal: !wrapsLines, vertical: true)
            }.foregroundStyle(theme.colors[traits.role]).padding(.vertical, theme.spacing.xxs / 2).frame(maxWidth: .infinity, alignment: .leading).background(fill).accessibilityAddTraits(selection)
                .onGeometryChange(for: CGRect.self) { [column] proxy in
                    proxy.frame(in: .named(column))
                } action: { frame in
                    rows.frames[row.number] = frame
                }.onDisappear { rows.frames[row.number] = nil }
        }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rows === rhs.rows && lhs.column == rhs.column && lhs.block.id == rhs.block.id && lhs.block.revision == rhs.block.revision && lhs.selected == rhs.selected && lhs.time == rhs.time
            && lhs.wrapsLines == rhs.wrapsLines
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogLine.Level {
    fileprivate func traits(_ symbols: ControlSymbols) -> (role: SolvedColorScheme.Role, symbol: SystemSymbol?) {
        switch self {
        case .output: (.primary, nil)
        case .error: (.destructive, symbols.warning)
        case .system: (.secondary, nil)
        }
    }
}
