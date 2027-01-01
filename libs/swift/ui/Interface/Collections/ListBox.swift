internal import Accessibility
internal import Clocks
internal import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ListBox<Item: Identifiable, Row: View>: View where Item.ID: Sendable {
    private let outline: Outline<Item>
    private let section: ((Item) -> LocalizedStringResource?)?
    private let canActivate: ((Item) -> Bool)?
    private let isLocked: (Item) -> Bool
    private let activate: (Item) -> Void
    private let title: ((Item) -> LocalizedStringResource)?
    private let row: (Item, Bool) -> Row
    private let confirm: (() -> Void)?

    @Binding private var highlighted: Item.ID?
    @Binding private var expanded: Set<Item.ID>

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.disclosureIndentation) private var indentation
    @Environment(\.disclosureSymbol) private var disclosureSymbol

    @State private var hovered: Item.ID?
    @State private var visibleCount = 1
    @State private var isScrolling = false
    @State private var position = ScrollPosition(idType: Item.ID.self)

    public init(
        _ outline: Outline<Item>, highlighted: Binding<Item.ID?>, expanded: Binding<Set<Item.ID>> = .constant([]), title: ((Item) -> LocalizedStringResource)? = nil,
        section: ((Item) -> LocalizedStringResource?)? = nil, canActivate: ((Item) -> Bool)? = nil, isLocked: @escaping (Item) -> Bool = { _ in false }, confirm: (() -> Void)? = nil,
        activate: @escaping (Item) -> Void, @ContentBuilder row: @escaping (Item, _ isHighlighted: Bool) -> Row
    ) {
        (self.outline, self.section, self.title, self.row) = (outline, section, title, row)
        (self.canActivate, self.isLocked, self.confirm, self.activate) = (canActivate, isLocked, confirm, activate)
        (_highlighted, _expanded) = (highlighted, expanded)
    }

    public var body: some View {
        let rows = outline.visible(expanded: expanded)
        let reachable = canActivate == nil && outline.isFlat ? outline.ids : outline.reachable(in: rows) { canActivate?($0) != false }
        let active = { highlighted.flatMap { reachable.contains($0) ? $0 : nil } }
        let runs: [(title: LocalizedStringResource?, rows: ArraySlice<Outline<Item>.Row>)] = section.map { title in outline.sections(of: rows, titled: title) } ?? [(nil, rows[...])]
        let sections = runs.lazy.map { run in (id: section == nil ? nil : run.rows.first?.id, section: run) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                ForEach(sections, id: \.id) { _, section in
                    Section {
                        ForEach(section.rows) { entry in cell(entry, isReachable: reachable.contains(entry.id)) }
                    } header: {
                        section.title.map { title in
                            Text(title).textRole(.caption).foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.sm).padding(
                                .top, section.rows.startIndex == rows.startIndex ? 0 : theme.spacing.sm
                            ).accessibilityAddTraits(.isHeader)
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

    private func cell(_ entry: Outline<Item>.Row, isReachable: Bool) -> some View {
        let isExpanded = expanded.contains(entry.id)
        let indent = indentation?.nonnegativeFinite ?? theme.spacing.lg
        return HStack(spacing: 0) {
            outline.isFlat
                ? nil : disclosureSymbol.disclosureIndicator(isExpanded: isExpanded, in: theme).fontWeight(.semibold).frame(width: indent).opacity(entry.isBranch ? 1 : 0).accessibilityHidden(true)
            row(entry.item, isReachable && highlighted == entry.id)
        }.padding(.leading, CGFloat(entry.depth) * indent).contentShape(.rect).onTapGesture { choose(entry) }.allowsWindowActivationEvents().onHoverIntent(
            entry.id, tracking: Binding(get: { hovered }, set: { id in (hovered, highlighted) = (id, id ?? highlighted) }),
            isPaused: !isEnabled || isScrolling || !isReachable || (hovered == entry.id && highlighted != entry.id)
        ).accessibilityElement(children: .contain).accessibilityAddTraits(.isButton).accessibilityAction { choose(entry) }.accessibilityValue(
            isExpanded ? Text(.expanded) : Text(.collapsed), isEnabled: entry.isBranch
        ).disabled(!isReachable && !isLocked(entry.item)).id(entry.id)
    }

    private func step(_ delta: RovingDelta, among reachable: OrderedSet<Item.ID>) -> Bool {
        let next = outline.stepping(delta, from: highlighted, expanded: expanded, among: reachable)
        let previous = (highlighted, expanded)
        $highlighted.commit(next.current)
        $expanded.commit(next.expanded)
        let moved = previous != (highlighted, expanded)
        let announcement: AccessibilityNotification.Announcement? =
            switch expanded.count - previous.1.count {
            case 1...: .init(LocalizedStringResource.expanded.resolved(in: locale))
            case ..<0: .init(LocalizedStringResource.collapsed.resolved(in: locale))
            default: moved ? reachable.announcement(for: highlighted, in: locale) { id in outline[id].flatMap { title?($0.item) } } : nil
            }
        announcement?.post()
        return moved || previous == next
    }

    @discardableResult private func choose(_ row: Outline<Item>.Row?, confirming confirm: (() -> Void)? = nil) -> Bool {
        switch (isEnabled, row) {
        case (true, let row?) where row.isBranch:
            let opening = !expanded.contains(row.id)
            expanded[contains: row.id] = opening
            return expanded.contains(row.id) == opening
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

    @Environment(\.matchAnnouncementDelay) private var delay
    @Environment(\.continuousClock) private var clock
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        let announcement = query.allSatisfy(\.isWhitespace) ? nil : delay.map { Announcement(query: query, count: count, delay: $0, locale: locale) }
        content.task(id: announcement) {
            switch announcement {
            case let value? where (try? await clock.sleep(for: value.delay)) != nil && !Task.isCancelled:
                AccessibilityNotification.Announcement(LocalizedStringResource("\(value.count) matches", bundle: .module).resolved(in: value.locale)).post()
            default: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var matchAnnouncementDelay: Duration? = .seconds(1) }

extension OrderedSet {
    fileprivate func announcement(for current: Element?, in locale: Locale, title: (Element) -> LocalizedStringResource?) -> AccessibilityNotification.Announcement? {
        current.flatMap(firstIndex(of:)).flatMap { index in title(self[index]).map { AccessibilityNotification.Announcement(highlighting: $0.resolved(in: locale), at: index, of: count, in: locale) } }
    }
}

extension View {
    func onListStep(_ step: @escaping (Int) -> Bool) -> some View { onFieldKey([.upArrow, .downArrow]) { press in press.key.listOffset(with: press.modifiers).map(step) == true } }

    func onListStep<ID: Hashable>(
        in rows: OrderedSet<ID>, from current: @autoclosure @escaping () -> ID?, highlighting highlighted: Binding<ID?>, locale: Locale, title: @escaping (ID) -> LocalizedStringResource?
    ) -> some View {
        onListStep { offset in
            let next = RovingFocus.step(in: rows, current: current(), offset: offset)
            let previous = highlighted.wrappedValue
            highlighted.commit(next ?? previous)
            let accepted = highlighted.wrappedValue
            (accepted == previous ? nil : rows.announcement(for: accepted, in: locale, title: title))?.post()
            return next != nil && next == accepted
        }
    }

    func speaksMatches(_ count: Int, of query: String) -> some View { modifier(MatchCount(query: query, count: count)) }
}
