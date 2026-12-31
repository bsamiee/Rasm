public import AppKit
internal import Color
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
                Text("\(output.matchCount) lines", bundle: .module))
            Spacer(minLength: 0)
            let copied: LocalizedStringResource = output.transcript.selection == nil ? .copyAll : .copy
            let (title, symbol, toggle) = isSearching ? (LocalizedStringResource.dismiss, "xmark", closeSearch) : (.find, "magnifyingglass", openSearch)
            Group {
                Button(title, systemImage: symbol, action: toggle).help(Text(title))
                place == .bottom ? nil : Button(.followOutput, systemImage: "arrow.down.to.line") { place = .bottom }.help(Text(.followOutput))
                Button(copied, systemImage: "doc.on.doc") { copy(output.transcript.selection == nil ? output.transcript.blocks.map(\.lines) : output.selectedRows, time) }.disabled(output.isEmpty)
                    .help(Text(copied))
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
        dragged = transition.phase == .active ? lines?.start ?? dragged : nil
        switch (transition.phase, lines) {
        case (.active, let lines?) where isShown(lines.start), (.ended, let lines?) where isShown(lines.start):
            pressed = lines.start
            select(from: lines.start, to: lines.start == lines.end ? nil : lines.end)
        default: ()
        }
    }

    private func select(from anchor: Int?, to focus: Int?) {
        switch (anchor, focus) {
        case (let anchor?, let focus?):
            place = .held
            output.select(from: anchor, to: focus)
            isFocused = true
        case (nil, _), (_, nil): output.deselectAll()
        }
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
        switch await copy?.text() {
        case let text? where !Task.isCancelled && copying?.id == copy?.id:
            copying = nil
            copy?.write(text)
        case .some, nil: ()
        }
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

    @discardableResult @MainActor func write(_ text: String) -> Bool {
        let board = NSPasteboard(name: board)
        return board.changeCount == revision && board.replaceText(text) != nil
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

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rows === rhs.rows && lhs.column == rhs.column && lhs.block.id == rhs.block.id && lhs.block.revision == rhs.block.revision && lhs.selected == rhs.selected && lhs.time == rhs.time
            && lhs.wrapsLines == rhs.wrapsLines
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogLine.Level {
    fileprivate var traits: (role: SolvedColorScheme.Role, symbol: String?) {
        switch self {
        case .output: (.primary, nil)
        case .error: (.destructive, "exclamationmark.triangle")
        case .system: (.secondary, nil)
        }
    }
}
