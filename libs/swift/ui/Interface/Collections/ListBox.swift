internal import Accessibility
internal import Clocks
internal import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ListBox<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct SectionID: Hashable { let offset: Int }

    private let outline: Outline<Item>
    private let section: ((Item) -> LocalizedStringResource?)?
    private let canActivate: ((Item) -> Bool)?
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
        section: ((Item) -> LocalizedStringResource?)? = nil, canActivate: ((Item) -> Bool)? = nil, isLocked: @escaping (Item) -> Bool = { _ in false }, activate: @escaping (Item) -> Void,
        @ContentBuilder row: @escaping (Item, _ isHighlighted: Bool) -> Row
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
        let reachable = canActivate == nil && outline.isFlat ? outline.ids : outline.reachable(in: rows) { canActivate?($0) != false }
        let active = { highlighted.flatMap(reachable.firstIndex(of:)).map { reachable[$0] } }
        let runs: [(title: LocalizedStringResource?, rows: ArraySlice<Outline<Item>.Row>)] = section.map { title in outline.sections(of: rows, titled: title) } ?? [(nil, rows[...])]
        let sections = runs.enumerated().lazy.map { offset, run in (id: SectionID(offset: offset), section: run) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(sections, id: \.id) { id, section in
                    Section {
                        ForEach(section.rows) { entry in cell(entry, isReachable: reachable.contains(entry.id)) }
                    } header: {
                        section.title.map { title in
                            Text(title).textRole(.caption).foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.sm).padding(.top, id.offset > 0 ? theme.spacing.sm : 0)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }.scrollTargetLayout().padding(theme.spacing.xs)
        }.concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).scrollPosition($position).onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling }.onScrollTargetVisibilityChange(
            idType: Item.ID.self
        ) { ids in visibleCount = max(1, ids.count) }.focusable(isEnabled && !reachable.isEmpty).focusEffectDisabled().onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in
            navigate(press, among: reachable)
        }.onKeyPress(keys: [.return, .space], phases: .down) { press in choose(press.heldModifiers.isEmpty ? active().flatMap { outline[$0] } : nil) }.onChange(of: reachable.elements) {
            previous, current in highlighted = RovingFocus.reconcile(in: current, current: highlighted, previousOrder: previous)
        }.onChange(of: active(), initial: true) { _, current in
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
            row(entry.item, isReachable && highlighted == entry.id)
        }.padding(.leading, CGFloat(entry.depth) * theme.spacing.lg).contentShape(.rect).onTapGesture { choose(entry) }.allowsWindowActivationEvents().onHoverIntent(
            isPaused: !isEnabled || isScrolling || !isReachable || (hovered == entry.id && highlighted != entry.id)
        ) { isInside in
            hovered = isInside ? entry.id : nil
            highlighted = hovered ?? highlighted
        }.accessibilityElement(children: .contain).accessibilityAddTraits(.isButton).accessibilityAction { choose(entry) }.accessibilityValue(state, isEnabled: entry.isBranch).disabled(
            !isReachable && !isLocked(entry.item)
        ).id(entry.id)
    }

    private func navigate(_ press: KeyPress, among reachable: OrderedSet<Item.ID>) -> KeyPress.Result {
        let axes: Axis.Set = outline.isFlat ? .vertical : [.horizontal, .vertical]
        switch RovingDelta.movement(for: press.key, axes: axes, layoutDirection: layoutDirection, pageSize: visibleCount) {
        case let delta? where isEnabled && !reachable.isEmpty && press.heldModifiers.isEmpty:
            let next = outline.stepping(delta, from: highlighted, expanded: expanded, among: reachable)
            switch next.expanded.count - expanded.count {
            case 0: announce(next.current, among: reachable)
            case let change: AccessibilityNotification.Announcement(AttributedString(localized: change > 0 ? .expanded : .collapsed)).post()
            }
            (highlighted, expanded) = next
            return .handled
        default: return .ignored
        }
    }

    private func announce(_ id: Item.ID?, among reachable: OrderedSet<Item.ID>) {
        let row = id.flatMap { outline[$0] }
        switch (row.flatMap { row in title?(row.item) }, row.flatMap { row in reachable.firstIndex(of: row.id) }) {
        case (let title?, let index?): AccessibilityNotification.Announcement(highlighting: title, at: index, of: reachable.count).post()
        case (_, _): ()
        }
    }

    @discardableResult private func choose(_ row: Outline<Item>.Row?) -> KeyPress.Result {
        switch (isEnabled, row) {
        case (true, let row?) where row.isBranch: expanded[contains: row.id].toggle()
        case (true, let row?) where canActivate?(row.item) != false || isLocked(row.item): activate(row.item)
        default: return .ignored
        }
        return .handled
    }
}

private struct MatchCount: ViewModifier {
    struct Announcement: Equatable {
        let query: String
        let count: Int
        let delay: Duration
    }

    let announcement: Announcement?

    @Environment(\.continuousClock) private var clock

    func body(content: Content) -> some View {
        content.task(id: announcement) {
            switch announcement {
            case let announcement? where (try? await clock.sleep(for: announcement.delay)) != nil && !Task.isCancelled:
                AccessibilityNotification.Announcement(String(localized: "\(announcement.count) matches", bundle: .module)).post()
            default: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func speaksMatches(_ count: Int, of query: String, after delay: Duration = .seconds(1)) -> some View {
        modifier(MatchCount(announcement: query.allSatisfy(\.isWhitespace) ? nil : .init(query: query, count: count, delay: delay)))
    }
}
