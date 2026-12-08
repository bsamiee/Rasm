import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Carousel<Items: RandomAccessCollection, Card: View>: View where Items.Element: Identifiable {
    // --- [CONFIGURATION]
    private let items: OrderedDictionary<Items.Element.ID, Items.Element>
    private let spacing: CGFloat
    private let autoplay: Duration?
    private let card: (Items.Element) -> Card

    @Binding private var selection: Items.Element.ID?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPreference) private var motionPreference
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var hovering = false

    public init(
        _ items: Items,
        selection: Binding<Items.Element.ID?>,
        spacing: CGFloat = 0,
        autoplay: Duration? = nil,
        @ViewBuilder card: @escaping (Items.Element) -> Card,
    ) {
        self.items = OrderedDictionary(items.lazy.map { item in (item.id, item) }, uniquingKeysWith: { first, _ in first })
        _selection = selection
        self.spacing = spacing
        self.autoplay = autoplay
        self.card = card
    }

    // --- [TRACK]
    private struct Occurrence: Hashable {
        let lap: Int
        let id: Items.Element.ID
    }

    @State private var presented: Occurrence?
    @State private var middleLap = 0
    @State private var phase = ScrollPhase.idle

    private var laps: ClosedRange<Int> {
        let radius = items.count > 1 ? 2 : 0
        return (middleLap - radius)...(middleLap + radius)
    }

    private var occurrence: Occurrence? {
        guard let id = selectedID else { return nil }
        return nearest(id, from: presented)
    }

    private func nearest(_ id: Items.Element.ID, from source: Occurrence?) -> Occurrence {
        guard let source, laps.contains(source.lap), let from = items.index(forKey: source.id),
            let to = items.index(forKey: id)
        else { return Occurrence(lap: middleLap, id: id) }
        let distance = to - from
        let wrap = abs(distance) > items.count / 2 ? (distance > 0 ? -1 : 1) : 0
        let lap = source.lap + wrap
        return Occurrence(lap: laps.contains(lap) ? lap : source.lap, id: id)
    }

    private func neighbor(of source: Occurrence, forward: Bool) -> Occurrence? {
        guard items.count > 1, let index = items.index(forKey: source.id) else { return nil }
        let next = index + (forward ? 1 : -1)
        switch next {
            case ..<0: return Occurrence(lap: source.lap - 1, id: items.keys[items.count - 1])
            case items.count: return Occurrence(lap: source.lap + 1, id: items.keys[0])
            default: return Occurrence(lap: source.lap, id: items.keys[next])
        }
    }

    // --- [SELECTION]
    private struct SelectionRepair: Equatable {
        let requested: Items.Element.ID?
        let resolved: Items.Element.ID?
    }

    private var selectedID: Items.Element.ID? {
        if let selection, items[selection] != nil { return selection }
        return items.keys.first
    }

    @discardableResult
    private func select(_ target: Occurrence, transaction: Transaction) -> Bool {
        guard isEnabled, items[target.id] != nil, target != occurrence else { return false }
        return withTransaction(transaction) {
            if selection != target.id { selection = target.id }
            guard selection == target.id else { return false }
            presented = target
            return true
        }
    }

    // --- [PRESENTATION]
    public var body: some View {
        let requested = selection
        let selected = selectedID
        let repair = requested == selected ? nil : SelectionRepair(requested: requested, resolved: selected)
        let advance = nextAdvance
        VStack {
            ScrollViewReader(content: pages)
            PageIndicator(
                page: Binding(
                    get: { (selectedID.flatMap(items.index(forKey:)) ?? 0) + 1 },
                    set: { number in
                        guard number > 0, number <= items.count else { return }
                        _ = go(to: nearest(items.keys[number - 1], from: occurrence))
                    },
                ),
                pageCount: items.count,
            )
        }
        .onHover { hovering = $0 }
        .onDisappear {
            hovering = false
            phase = .idle
        }
        .focusable(isEnabled && items.count > 1)
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end], phases: [.down, .repeat], action: navigate)
        .onChange(of: repair, initial: true) { _, repair in
            if let repair, selection == repair.requested { selection = repair.resolved }
        }
        .onChange(of: selected) { _, _ in
            presented = occurrence
        }
        .task(id: advance) {
            guard let advance else { return }
            do {
                try await Task.sleep(for: advance.interval)
            } catch {
                return
            }
            guard !Task.isCancelled, canAutoplay, occurrence == advance.current else { return }
            _ = go(to: advance.next)
        }
    }

    private func pages(_ proxy: ScrollViewProxy) -> some View {
        let active = occurrence
        let peeking = items.count > 1
        let inset = max(0, spacing) + (theme.metrics.itemSpacing ?? 0)
        let reduceMotion = motionPreference == .disabled
        let position = Binding<Occurrence?>(
            get: { occurrence },
            set: { target, transaction in
                guard isEnabled, phase != .animating, let target, target != occurrence, laps.contains(target.lap),
                    items[target.id] != nil
                else { return }
                if !select(target, transaction: transaction), let accepted = occurrence {
                    var restore = Transaction(animation: nil)
                    restore.disablesAnimations = true
                    withTransaction(restore) { proxy.scrollTo(accepted, anchor: .center) }
                }
            },
        )
        return ScrollView(.horizontal) {
            LazyHStack(spacing: spacing) {
                ForEach(laps, id: \.self) { lap in
                    ForEach(items.elements, id: \.key) { item in
                        let occurrence = Occurrence(lap: lap, id: item.key)
                        card(item.value)
                            .containerRelativeFrame(.horizontal) { width, _ in
                                peeking ? width - 2 * min(inset, width / 4) : width
                            }
                            .scrollTransition(.interactive.threshold(.centered), axis: .horizontal) { view, phase in
                                view.scaleEffect(y: phase.isIdentity || reduceMotion ? 1 : 0.9)
                            }
                            .disabled(active != occurrence)
                            .accessibilityHidden(active != occurrence)
                            .id(occurrence)
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne, anchor: .center))
        .scrollPosition(id: position, anchor: .center)
        .scrollDisabled(!isEnabled)
        .scrollIndicators(.hidden)
        .onScrollPhaseChange { _, phase in
            self.phase = phase
            if phase == .idle, let active = occurrence, active.lap != middleLap {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { middleLap = active.lap }
            }
        }
    }

    // --- [NAVIGATION]
    private func navigate(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.shift, .command, .option, .control]), let source = occurrence else { return .ignored }
        let forward = (press.key == .rightArrow) == (layoutDirection == .leftToRight)
        let target: Occurrence? =
            switch press.key {
                case .home: items.keys.first.map { id in nearest(id, from: source) }
                case .end: items.keys.last.map { id in nearest(id, from: source) }
                default: neighbor(of: source, forward: forward)
            }
        guard let target else { return .ignored }
        return go(to: target) ? .handled : .ignored
    }

    private func go(to target: Occurrence) -> Bool {
        guard let source = occurrence, laps.contains(target.lap) else { return false }
        let animate = motionPreference == .system
        var transaction = Transaction(animation: animate ? .smooth : nil)
        transaction.disablesAnimations = !animate
        guard select(target, transaction: transaction) else { return false }
        if !animate || abs(target.lap - middleLap) > 1 {
            var update = Transaction(animation: nil)
            update.disablesAnimations = true
            withTransaction(update) { middleLap = animate ? source.lap : target.lap }
        }
        return true
    }

    // --- [AUTOPLAY]
    private struct Advance: Equatable {
        let current: Occurrence
        let next: Occurrence
        let interval: Duration
    }

    private var canAutoplay: Bool {
        isEnabled && phase == .idle && !hovering && !focused && !voiceOver && scenePhase == .active && motionPreference == .system
    }

    private var nextAdvance: Advance? {
        guard let autoplay, autoplay > .zero, canAutoplay, let current = occurrence,
            let next = neighbor(of: current, forward: true)
        else { return nil }
        return Advance(current: current, next: next, interval: autoplay)
    }
}
