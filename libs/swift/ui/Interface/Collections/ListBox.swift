internal import Accessibility
internal import Clocks
internal import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ListBox<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private struct SectionID: Hashable { let root: Item.ID? }

    private let outline: Outline<Item>
    private let section: ((Item) -> LocalizedStringResource?)?
    private let canActivate: ((Item) -> Bool)?
    private let isLocked: (Item) -> Bool
    private let activate: (Item) -> Void
    private let title: ((Item) -> LocalizedStringResource)?
    private let row: (Item, Bool) -> Row
    private var confirm: (() -> Void)?

    @Binding private var highlighted: Item.ID?
    @Binding private var expanded: Set<Item.ID>

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled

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
        let active = { highlighted.flatMap { reachable.contains($0) ? $0 : nil } }
        let runs: [(title: LocalizedStringResource?, rows: ArraySlice<Outline<Item>.Row>)] = section.map { title in outline.sections(of: rows, titled: title) } ?? [(nil, rows[...])]
        let sections = runs.map { run in (id: SectionID(root: section == nil ? nil : run.rows.first?.id), section: run) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(sections, id: \.id) { id, section in
                    Section {
                        ForEach(section.rows) { entry in cell(entry, isReachable: reachable.contains(entry.id)) }
                    } header: {
                        section.title.map { title in
                            Text(title).textRole(.caption).foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.sm).padding(.top, id == sections.first?.id ? 0 : theme.spacing.sm)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }.scrollTargetLayout().padding(theme.spacing.xs)
        }.swipeActionsContainer().concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).scrollPosition($position).onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling }
            .onScrollTargetVisibilityChange(idType: Item.ID.self) { ids in visibleCount = max(1, ids.count { reachable.contains($0) }) }.focusable(isEnabled && !reachable.isEmpty)
            .focusEffectDisabled().onRovingMoveCommand(axes: outline.isFlat ? .vertical : [.vertical, .horizontal], pageSize: visibleCount) { delta in step(delta, among: reachable) }.onFieldKey(
                [.return, .space], phases: .down
            ) { press in press.heldModifiers.isEmpty && choose(active().flatMap { outline[$0] }, confirming: press.key == .return ? confirm : nil) }.onChange(of: reachable.elements) {
                previous, current in highlighted = RovingFocus.reconcile(in: current, current: highlighted, previousOrder: previous)
            }.onChange(of: active(), initial: true) { _, current in $position.commit((current == hovered ? nil : current).map { ScrollPosition(id: $0) } ?? position) }.offersReload()
            .accessibilityElement(children: .contain)
    }

    func confirming(_ confirm: @escaping () -> Void) -> Self {
        var list = self
        list.confirm = confirm
        return list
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
            entry.id, tracking: Binding(get: { hovered }, set: { id in (hovered, highlighted) = (id, id ?? highlighted) }),
            isPaused: !isEnabled || isScrolling || !isReachable || (hovered == entry.id && highlighted != entry.id)
        ).accessibilityElement(children: .contain).accessibilityAddTraits(.isButton).accessibilityAction { choose(entry) }.accessibilityValue(state, isEnabled: entry.isBranch).disabled(
            !isReachable && !isLocked(entry.item)
        ).id(entry.id)
    }

    private func step(_ delta: RovingDelta, among reachable: OrderedSet<Item.ID>) -> Bool {
        let next = outline.stepping(delta, from: highlighted, expanded: expanded, among: reachable)
        announcement(of: next, among: reachable)?.post()
        (highlighted, expanded) = next
        return true
    }

    private func announcement(of next: (current: Item.ID?, expanded: Set<Item.ID>), among reachable: OrderedSet<Item.ID>) -> AccessibilityNotification.Announcement? {
        let row = next.current.flatMap { outline[$0] }
        return switch (next.expanded.count - expanded.count, row.flatMap { title?($0.item) }, row.flatMap { reachable.firstIndex(of: $0.id) }) {
        case (1..., _, _): .init(LocalizedStringResource.expanded.resolved(in: locale))
        case (..<0, _, _): .init(LocalizedStringResource.collapsed.resolved(in: locale))
        case (_, let title?, let index?): .init(highlighting: title.resolved(in: locale), at: index, of: reachable.count, in: locale)
        case (_, _, _): nil
        }
    }

    @discardableResult private func choose(_ row: Outline<Item>.Row?, confirming confirm: (() -> Void)? = nil) -> Bool {
        switch (isEnabled, row) {
        case (true, let row?) where row.isBranch: expanded[contains: row.id].toggle()
        case (true, let row?) where canActivate?(row.item) != false || isLocked(row.item): (confirm ?? { activate(row.item) })()
        default: return false
        }
        return true
    }
}

private struct MatchCount: ViewModifier {
    private struct Announcement: Equatable {
        let query: String
        let count: Int
        let delay: Duration
        let locale: Locale
    }

    let query: String
    let count: Int
    let delay: Duration

    @Environment(\.continuousClock) private var clock
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        let announcement = query.allSatisfy(\.isWhitespace) ? nil : Announcement(query: query, count: count, delay: delay, locale: locale)
        content.task(id: announcement) {
            do {
                try await clock.sleep(for: delay)
                try Task.checkCancellation()
            } catch { return }
            announcement.map { AccessibilityNotification.Announcement(LocalizedStringResource("\($0.count) matches", bundle: .module).resolved(in: $0.locale)) }?.post()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func onListStep(_ step: @escaping (Int) -> Bool) -> some View { onFieldKey([.upArrow, .downArrow]) { press in press.key.listOffset(with: press.modifiers).map(step) == true } }

    func onListStep<ID: Hashable>(
        in rows: OrderedSet<ID>, from current: @autoclosure @escaping () -> ID?, highlighting highlighted: Binding<ID?>, locale: Locale, title: @escaping (ID) -> LocalizedStringResource?
    ) -> some View {
        onListStep { offset in
            let next = RovingFocus.step(in: rows, current: current(), offset: offset)
            let place: (title: LocalizedStringResource, index: Int)? = next.flatMap(rows.firstIndex(of:)).flatMap { index in title(rows[index]).map { title in (title, index) } }
            highlighted.wrappedValue = next ?? highlighted.wrappedValue
            place.map { place in AccessibilityNotification.Announcement(highlighting: place.title.resolved(in: locale), at: place.index, of: rows.count, in: locale) }?.post()
            return next != nil
        }
    }

    func speaksMatches(_ count: Int, of query: String, after delay: Duration = .seconds(1)) -> some View { modifier(MatchCount(query: query, count: count, delay: delay)) }
}
