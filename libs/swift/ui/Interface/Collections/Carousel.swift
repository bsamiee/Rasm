internal import Appearance
internal import Errors
internal import Interaction
internal import Motion
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Carousel<Item: Identifiable, ItemContent: View>: View {
    // --- [STATE]

    private let items: [Item]
    @Binding private var selection: Int
    private let axis: Axis
    private let spacing: CGFloat
    private let showsIndicator: Bool
    private let itemContent: (Item) -> ItemContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    public init(
        _ items: some RandomAccessCollection<Item>, selection: Binding<Int>, axis: Axis = .horizontal, spacing: CGFloat = 12, showsIndicator: Bool = true,
        @ContentBuilder content: @escaping (Item) -> ItemContent
    ) {
        self.items = Array(items)
        _selection = selection
        self.axis = axis
        self.spacing = spacing.isFinite ? max(0, spacing) : 12
        self.showsIndicator = showsIndicator
        itemContent = content
    }

    private var index: Int { selection.clamped(to: 0...max(0, items.count - 1)) }

    private func select(_ next: Int) { withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) { selection = next } }

    // --- [BODY]

    public var body: some View {
        let (axes, cross): (Axis.Set, Axis) = axis == .horizontal ? (.horizontal, .vertical) : (.vertical, .horizontal)
        let pages = ForEach(items) { item in itemContent(item).containerRelativeFrame(axes) }
        let position = Binding<Item.ID?>(get: { items.isEmpty ? nil : items[index].id }, set: { id in items.firstIndex { item in item.id == id }.map { selection = $0 } })

        AnyLayout(along: cross, spacing: theme.spacing.sm) {
            ScrollView(axes) {
                switch axis {
                case .horizontal: LazyHStack(spacing: spacing) { pages }.scrollTargetLayout()
                case .vertical: LazyVStack(spacing: spacing) { pages }.scrollTargetLayout()
                }
            }.scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne)).scrollPosition(id: position).scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: axes).focusable(
                isEnabled && items.count > 1
            ).focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused).onRovingMoveCommand(axes: axes) { delta in
                let target: Int? =
                    switch delta {
                    case .left, .up: index - 1
                    case .right, .down: index + 1
                    case .home: items.startIndex
                    case .end: items.endIndex - 1
                    case .pageUp, .pageDown: nil
                    }
                let next = target.flatMap { items.indices.contains($0) && $0 != index ? $0 : nil }
                next.map(select)
                return next != nil
            }

            showsIndicator ? PageIndicator(page: Binding(get: { index + 1 }, set: { number in select(number - 1) }), pageCount: items.count, axis: axis) : nil
        }.correcting($selection, to: index).trackFocusModality()
    }
}
