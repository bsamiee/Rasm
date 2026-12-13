internal import Algorithms
internal import ConcurrencyExtras
internal import Foundation
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Carousel<Item: Identifiable, ItemContent: View>: View {
    // --- [STATE]

    private struct Advance: Equatable {
        let from: Item.ID
        let to: Item.ID
        let interval: Duration
    }

    private let items: [Item]
    private let selection: Binding<Item.ID?>?
    private let axis: Axis
    private let spacing: CGFloat?
    private let showsIndicator: Bool
    private let showsArrows: Bool
    private let boundary: RovingBoundary
    private let advanceInterval: Duration?
    private let itemContent: (Item) -> ItemContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @State private var localSelection: Item.ID?
    @State private var isHovered = false
    @State private var phase = ScrollPhase.idle

    public init(
        _ items: some RandomAccessCollection<Item>, selection: Binding<Item.ID?>? = nil, axis: Axis = .horizontal, spacing: CGFloat? = nil, showsIndicator: Bool = true, showsArrows: Bool = true,
        boundary: RovingBoundary = .clamp, advanceInterval: Duration? = nil, @ContentBuilder content: @escaping (Item) -> ItemContent
    ) {
        self.items = items.uniqued(on: \.id)
        self.selection = selection
        self.axis = axis
        self.spacing = spacing.flatMap { gap in gap.isFinite ? max(0, gap) : nil }
        self.showsIndicator = showsIndicator
        self.showsArrows = showsArrows
        self.boundary = boundary
        self.advanceInterval = advanceInterval.flatMap { $0 > .zero ? $0 : nil }
        itemContent = content
    }

    // --- [PAGING]

    public var body: some View {
        let (axes, cross): (Axis.Set, Axis) = axis == .horizontal ? (.horizontal, .vertical) : (.vertical, .horizontal)
        let ids = items.map(\.id)
        let chosen = selection ?? $localSelection
        let index = chosen.wrappedValue.flatMap { ids.firstIndex(of: $0) } ?? 0
        let current = items.isEmpty ? nil : items[index].id
        let position = Binding<Item.ID?>(
            get: { current },
            set: { id in
                switch id {
                case let id? where ids.contains(id): chosen.wrappedValue = id
                default: break
                }
            })
        let gap = spacing ?? theme.spacing.md
        let pages = ForEach(items) { item in itemContent(item).containerRelativeFrame(axes) }
        let canPage = isEnabled && ids.count > 1
        let controlsVisible = canPage && (isHovered || isFocused)
        let nextAdvance = automaticAdvance(from: current, in: ids, enabled: canPage)

        AnyLayout(along: cross, spacing: theme.spacing.sm) {
            ScrollView(axes) {
                switch axis {
                case .horizontal: LazyHStack(spacing: gap) { pages }.scrollTargetLayout()
                case .vertical: LazyVStack(spacing: gap) { pages }.scrollTargetLayout()
                }
            }.scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne)).scrollPosition(id: position).scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: axes).focusable(canPage)
                .focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused).onRovingMoveCommand(axes: axes) { move($0, from: current, in: ids, selection: chosen) }
                .onScrollPhaseChange { _, next in phase = next }.onRestFilteredHover(suppress: !isEnabled) { isHovered = $0 != .ended }.overlay {
                    showsArrows ? arrows(visible: controlsVisible, current: current, ids: ids, selection: chosen) : nil
                }.accessibilityScrollAction { edge in
                    let direction: RovingDelta =
                        switch edge {
                        case .top: .up
                        case .bottom: .down
                        case .leading: .left
                        case .trailing: .right
                        }
                    _ = move(direction, from: current, in: ids, selection: chosen)
                }

            showsIndicator ? PageIndicator(page: Binding(get: { index + 1 }, set: { page in select(ids[page - 1], in: chosen) }), pageCount: ids.count, axis: axis) : nil
        }.correcting(chosen, to: current).task(id: nextAdvance) {
            switch nextAdvance {
            case let advance?:
                switch await Result(catching: { try await Task.sleep(for: advance.interval) }) {
                case .success where !Task.isCancelled && chosen.wrappedValue == advance.from: select(advance.to, in: chosen)
                case .success, .failure: break
                }
            case nil: break
            }
        }.accessibilityElement(children: .contain)
    }

    private func arrows(visible: Bool, current: Item.ID?, ids: [Item.ID], selection: Binding<Item.ID?>) -> some View {
        let previous = RovingFocus.step(in: ids, current: current, offset: -1, boundary: boundary).flatMap { $0 == current ? nil : $0 }
        let next = RovingFocus.step(in: ids, current: current, offset: 1, boundary: boundary).flatMap { $0 == current ? nil : $0 }
        let previousSymbol = axis == .horizontal ? "chevron.backward" : "chevron.up"
        let nextSymbol = axis == .horizontal ? "chevron.forward" : "chevron.down"

        return AnyLayout(along: axis, spacing: theme.spacing.sm) {
            Button(LocalizedStringResource("Previous page", bundle: .module), systemImage: previousSymbol) {
                switch previous {
                case let id?: select(id, in: selection)
                case nil: break
                }
            }.disabled(previous == nil)
            Spacer(minLength: 0)
            Button(LocalizedStringResource("Next page", bundle: .module), systemImage: nextSymbol) {
                switch next {
                case let id?: select(id, in: selection)
                case nil: break
                }
            }.disabled(next == nil)
        }.labelStyle(.iconOnly).buttonStyle(.bordered).padding(theme.spacing.sm).opacity(visible ? 1 : 0).disabled(!visible).allowsHitTesting(visible).accessibilityHidden(!visible).motionAnimation(
            theme.motion.animation(for: .snappy), value: visible)
    }

    private func move(_ delta: RovingDelta, from current: Item.ID?, in ids: [Item.ID], selection: Binding<Item.ID?>) -> Bool {
        let destination: Item.ID? =
            switch delta {
            case .left, .up: RovingFocus.step(in: ids, current: current, offset: -1, boundary: boundary)
            case .right, .down: RovingFocus.step(in: ids, current: current, offset: 1, boundary: boundary)
            case .home: ids.first
            case .end: ids.last
            case .pageUp, .pageDown: nil
            }
        switch (isEnabled, destination) {
        case (true, let target?) where target != current:
            select(target, in: selection)
            return true
        default: return false
        }
    }

    private func select(_ id: Item.ID, in selection: Binding<Item.ID?>) { withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) { selection.wrappedValue = id } }

    private func automaticAdvance(from current: Item.ID?, in ids: [Item.ID], enabled: Bool) -> Advance? {
        let paused = isHovered || isFocused || phase != .idle || renderActivity.isPaused || !motionPolicy.permitsAmbientMotion
        return switch (enabled && !paused, advanceInterval, current) {
        case (true, let interval?, let id?): RovingFocus.step(in: ids, current: id, offset: 1, boundary: .wrap).map { Advance(from: id, to: $0, interval: interval) }
        default: nil
        }
    }
}
