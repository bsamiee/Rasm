internal import Appearance
internal import Interaction
internal import Motion
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Carousel<Items: RandomAccessCollection, ItemContent: View>: View where Items.Element: Identifiable {
    // --- [STATE]

    private let items: [Items.Element]
    @Binding private var selection: Int
    private let axis: Axis
    private let spacing: CGFloat
    private let showsIndicator: Bool
    private let itemContent: (Items.Element) -> ItemContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    public init(
        _ items: Items,
        selection: Binding<Int>,
        axis: Axis = .horizontal,
        spacing: CGFloat = 12,
        showsIndicator: Bool = true,
        @ContentBuilder content: @escaping (Items.Element) -> ItemContent,
    ) {
        self.items = Array(items)
        _selection = selection
        self.axis = axis
        self.spacing = spacing.isFinite ? max(0, spacing) : 12
        self.showsIndicator = showsIndicator
        self.itemContent = content
    }

    private var currentIndex: Int { min(max(0, selection), max(0, items.count - 1)) }

    // --- [BODY]

    public var body: some View {
        let count = items.count
        let axes: Axis.Set = axis == .horizontal ? .horizontal : .vertical
        let position = Binding<Items.Element.ID?>(
            get: { items.indices.contains(currentIndex) ? items[currentIndex].id : nil },
            set: { id in
                if let index = items.firstIndex(where: { item in item.id == id }) { selection = index }
            },
        )
        let page = Binding(
            get: { currentIndex + 1 },
            set: { nextPage in
                withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) {
                    selection = min(max(0, nextPage - 1), max(0, count - 1))
                }
            },
        )
        let layout =
            switch axis {
                case .horizontal: AnyLayout(VStackLayout(spacing: theme.spacing.sm))
                case .vertical: AnyLayout(HStackLayout(spacing: theme.spacing.sm))
            }

        layout {
            ScrollView(axes) {
                switch axis {
                    case .horizontal:
                        LazyHStack(spacing: spacing) { pages(axes) }
                            .scrollTargetLayout()
                    case .vertical:
                        LazyVStack(spacing: spacing) { pages(axes) }
                            .scrollTargetLayout()
                }
            }
            .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
            .scrollPosition(id: position)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: axes)
            .focusable(isEnabled && count > 1)
            .focused($isFocused)
            .focusEffectDisabled()
            .focusVisibleRing(isFocused: isFocused)
            .onRovingMoveCommand(axes: axes) { delta in
                guard let next = nextIndex(delta), next != currentIndex else { return false }
                withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) { selection = next }
                return true
            }

            if showsIndicator, count > 1 {
                PageIndicator(page: page, pageCount: count, axis: axis)
            }
        }
        .onChange(of: [selection, count], initial: true) {
            if selection != currentIndex { selection = currentIndex }
        }
        .trackFocusModality()
    }

    @ContentBuilder
    private func pages(_ axes: Axis.Set) -> some View {
        ForEach(items) { item in
            itemContent(item)
                .containerRelativeFrame(axes)
        }
    }

    // --- [INTERACTION]

    private func nextIndex(_ delta: RovingDelta) -> Int? {
        guard !items.isEmpty else { return nil }
        let target: Int? =
            switch (axis, delta) {
                case (.horizontal, .left), (.vertical, .up):
                    currentIndex - 1
                case (.horizontal, .right), (.vertical, .down):
                    currentIndex + 1
                case (_, .home): items.startIndex
                case (_, .end): items.count - 1
                default: nil
            }
        return target.map { min(max(0, $0), items.count - 1) }
    }
}
