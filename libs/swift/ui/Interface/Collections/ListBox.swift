internal import Accessibility
internal import Clocks
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ListBox<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct RowSection: Identifiable {
        struct ID: Hashable { let offset: Int }

        let id: ID
        let title: LocalizedStringResource?
        let rows: ArraySlice<Outline<Item>.Row>
    }

    private let outline: Outline<Item>
    private let section: ((Item) -> LocalizedStringResource?)?
    private let canActivate: (Item) -> Bool
    private let isLocked: (Item) -> Bool
    private let activate: (Item) -> Void
    private let title: ((Item) -> LocalizedStringResource)?
    private let row: (Item, Bool) -> Row
    @Binding private var highlighted: Item.ID?
    @Binding private var expanded: Set<Item.ID>

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var hovered: Item.ID?
    @State private var visibleCount = 1
    @State private var isScrolling = false
    @State private var position = ScrollPosition(idType: Item.ID.self)

    public init(
        _ outline: Outline<Item>, highlighted: Binding<Item.ID?>, expanded: Binding<Set<Item.ID>> = .constant([]), title: ((Item) -> LocalizedStringResource)? = nil,
        section: ((Item) -> LocalizedStringResource?)? = nil, canActivate: @escaping (Item) -> Bool = { _ in true }, isLocked: @escaping (Item) -> Bool = { _ in false },
        activate: @escaping (Item) -> Void, @ContentBuilder row: @escaping (Item, _ isHighlighted: Bool) -> Row
    ) {
        self.outline = outline
        self.section = section
        self.canActivate = canActivate
        self.isLocked = isLocked
        self.activate = activate
        self.title = title
        self.row = row
        _highlighted = highlighted
        _expanded = expanded
    }

    public var body: some View {
        let rows = outline.visible(expanded: expanded)
        let reachable = rows.filter { row in row.isBranch || canActivate(row.item) }.map(\.id)
        let runs: [(title: LocalizedStringResource?, rows: ArraySlice<Outline<Item>.Row>)] = section.map { title in outline.sections(of: rows, titled: title) } ?? [(nil, rows[...])]
        let sections = runs.enumerated().map { offset, run in RowSection(id: .init(offset: offset), title: run.title, rows: run.rows) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.rows) { entry in cell(entry, isReachable: entry.isBranch || canActivate(entry.item)) }
                    } header: {
                        section.title.map { title in
                            Text(title).textRole(.caption).foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.sm).padding(.top, section.id.offset > 0 ? theme.spacing.sm : 0)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }.scrollTargetLayout().padding(theme.spacing.xs)
        }.concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).scrollPosition($position).onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling }.onScrollTargetVisibilityChange(
            idType: Item.ID.self
        ) { ids in visibleCount = max(1, ids.count) }.focusable(isEnabled && !reachable.isEmpty).focusEffectDisabled().onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in
            navigate(press, among: reachable)
        }.onKeyPress(keys: [.return, .space], phases: .down) { press in
            let target = press.heldModifiers.isEmpty ? highlighted.flatMap { outline[$0] } : nil
            return target.map { row in
                choose(row)
                return .handled
            } ?? .ignored
        }.onChange(of: reachable) { previous, current in highlighted = RovingFocus.reconcile(in: current, current: highlighted, previousOrder: previous) }.onChange(of: highlighted, initial: true) {
            _, current in
            switch current {
            case let id? where id != hovered: position.scrollTo(id: id)
            case .some, nil: ()
            }
        }.offersReload().accessibilityElement(children: .contain)
    }

    private func cell(_ entry: Outline<Item>.Row, isReachable: Bool) -> some View {
        let (turn, state) = expanded.contains(entry.id) ? (Angle.degrees(90), Text(.expanded)) : (.zero, Text(.collapsed))
        return HStack(spacing: 0) {
            outline.isFlat
                ? nil
                : Image(systemName: "chevron.right").font(theme.typography.caption.weight(.semibold)).foregroundStyle(theme.colors.secondary).rotationEffect(turn).flipsForRightToLeftLayoutDirection(
                    true
                ).frame(width: theme.spacing.lg).opacity(entry.isBranch ? 1 : 0).accessibilityHidden(true)
            row(entry.item, highlighted == entry.id)
        }.padding(.leading, CGFloat(entry.depth) * theme.spacing.lg).contentShape(.rect).onTapGesture { choose(entry) }.allowsWindowActivationEvents().onHoverIntent(
            isPaused: isScrolling || !isReachable || (hovered == entry.id && highlighted != entry.id)
        ) { isInside in
            hovered = isInside ? entry.id : nil
            highlighted = hovered ?? highlighted
        }.accessibilityElement(children: .contain).accessibilityAddTraits(.isButton).accessibilityAction { choose(entry) }.accessibilityValue(state, isEnabled: entry.isBranch).disabled(
            !isReachable && !isLocked(entry.item)
        ).id(entry.id)
    }

    private func navigate(_ press: KeyPress, among reachable: [Item.ID]) -> KeyPress.Result {
        let axes: Axis.Set = outline.isFlat ? .vertical : [.horizontal, .vertical]
        let delta = press.heldModifiers.isEmpty ? RovingDelta.movement(for: press.key, axes: axes, layoutDirection: layoutDirection, pageSize: visibleCount) : nil
        return delta.map { delta in
            let next = outline.stepping(delta, from: highlighted, expanded: expanded, where: canActivate)
            switch next.expanded.count - expanded.count {
            case 0: announce(next.current, among: reachable)
            case let change: AccessibilityNotification.Announcement(AttributedString(localized: change > 0 ? .expanded : .collapsed)).post()
            }
            (highlighted, expanded) = next
            return .handled
        } ?? .ignored
    }

    private func announce(_ id: Item.ID?, among reachable: [Item.ID]) {
        let row = id.flatMap { outline[$0] }
        switch (row.flatMap { row in title?(row.item) }, row.flatMap { row in reachable.firstIndex(of: row.id) }) {
        case (let title?, let index?): AccessibilityNotification.Announcement(highlighting: title, at: index, of: reachable.count).post()
        case (_, _): ()
        }
    }

    private func choose(_ row: Outline<Item>.Row) {
        switch (isEnabled, row.isBranch) {
        case (true, true): expanded[contains: row.id].toggle()
        case (true, false) where canActivate(row.item) || isLocked(row.item): activate(row.item)
        case (true, false), (false, _): ()
        }
    }
}

private struct MatchCount: ViewModifier {
    let query: String
    let count: Int

    @Environment(\.continuousClock) private var clock

    func body(content: Content) -> some View {
        content.task(id: query) {
            switch query.allSatisfy(\.isWhitespace) {
            case false where (try? await clock.sleep(for: .seconds(1))) != nil: AccessibilityNotification.Announcement(String(localized: "\(count) matches", bundle: .module)).post()
            case _: ()
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { func speaksMatches(_ count: Int, of query: String) -> some View { modifier(MatchCount(query: query, count: count)) } }
