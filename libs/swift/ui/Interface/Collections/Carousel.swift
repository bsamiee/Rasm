internal import Appearance
internal import Interaction
internal import Motion
internal import Pointer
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
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled

    @State private var viewportExtent: CGFloat = 0
    @State private var dragOffset: CGFloat = 0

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

    // --- [BODY]

    public var body: some View {
        let count = items.count
        let clampedIndex = count > 0 ? min(max(0, selection), count - 1) : 0
        let stepStride = max(1, viewportExtent + spacing)
        let directionSign: CGFloat = axis == .horizontal && layoutDirection == .rightToLeft ? -1 : 1
        let settledOffset = -CGFloat(clampedIndex) * stepStride * directionSign
        let totalOffset = settledOffset + dragOffset
        let pageBinding = Binding<Int>(
            get: { clampedIndex + 1 },
            set: { nextPage in selection = min(max(0, nextPage - 1), max(0, count - 1)) },
        )
        let stackLayout =
            switch axis {
                case .horizontal: AnyLayout(HStackLayout(spacing: spacing))
                case .vertical: AnyLayout(VStackLayout(spacing: spacing))
            }

        VStack(spacing: theme.spacing.sm) {
            ZStack(alignment: .topLeading) {
                stackLayout {
                    ForEach(items) { item in
                        itemContent(item)
                            .frame(
                                width: axis == .horizontal && viewportExtent > 0 ? viewportExtent : nil,
                                height: axis == .vertical && viewportExtent > 0 ? viewportExtent : nil,
                            )
                    }
                }
                .offset(
                    x: axis == .horizontal ? totalOffset : 0,
                    y: axis == .vertical ? totalOffset : 0,
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
            .contentShape(.rect)
            .onGeometryChange(for: CGFloat.self) { [axis] proxy in
                axis == .horizontal ? proxy.size.width : proxy.size.height
            } action: { extent in
                if extent.isFinite, extent > 0 { viewportExtent = extent }
            }
            .pointerDrag(
                Drag.Configuration(
                    minimumDistance: 4,
                    axisLock: axis == .horizontal ? .horizontal : .vertical,
                    cancelsOnEscape: true,
                ),
                isEnabled: isEnabled && count > 1,
            ) { transition in
                handleDrag(transition, currentIndex: clampedIndex, count: count, stepStride: stepStride, directionSign: directionSign)
            }
            .focusable(isEnabled && count > 1)
            .onRovingMoveCommand(axes: axis == .horizontal ? .horizontal : .vertical) { delta in
                stepKeyboard(delta, currentIndex: clampedIndex, count: count)
            }
            .onChange(of: count, initial: true) { _, nextCount in
                let clamped = nextCount > 0 ? min(max(0, selection), nextCount - 1) : 0
                if selection != clamped { selection = clamped }
            }

            if showsIndicator, count > 1 {
                PageIndicator(page: pageBinding, pageCount: count, axis: .horizontal)
            }
        }
    }

    // --- [INTERACTION]

    private func handleDrag(
        _ transition: Drag.Transition,
        currentIndex: Int,
        count: Int,
        stepStride: CGFloat,
        directionSign: CGFloat,
    ) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                let rawDelta = axis == .horizontal ? sample.translation.width : sample.translation.height
                let atLeadingEdge = currentIndex == 0 && rawDelta * directionSign > 0
                let atTrailingEdge = currentIndex == count - 1 && rawDelta * directionSign < 0
                dragOffset = atLeadingEdge || atTrailingEdge ? rawDelta * 0.35 : rawDelta
            case (.ended, let sample?):
                let translation = (axis == .horizontal ? sample.translation.width : sample.translation.height) * directionSign
                let velocity = (axis == .horizontal ? sample.velocity.dx : sample.velocity.dy) * directionSign
                let projected = translation + velocity * 0.16
                let step: Int =
                    switch projected {
                        case let amount where amount <= -stepStride * 0.25: 1
                        case let amount where amount >= stepStride * 0.25: -1
                        default: 0
                    }
                let nextIndex = min(max(0, currentIndex + step), count - 1)
                let animation = theme.motion.animation(for: .snappy, policy: motionPolicy)
                withAnimation(animation) {
                    selection = nextIndex
                    dragOffset = 0
                }
            case (.cancelled, _), (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                let animation = theme.motion.animation(for: .snappy, policy: motionPolicy)
                withAnimation(animation) {
                    dragOffset = 0
                }
        }
    }

    private func stepKeyboard(_ delta: RovingDelta, currentIndex: Int, count: Int) -> Bool {
        let offset: Int? =
            switch (axis, delta) {
                case (.horizontal, .left), (.vertical, .up): -1
                case (.horizontal, .right), (.vertical, .down): 1
                case (_, .home): -currentIndex
                case (_, .end): (count - 1) - currentIndex
                default: nil
            }
        guard let offset else { return false }
        let nextIndex = min(max(0, currentIndex + offset), count - 1)
        guard nextIndex != currentIndex else { return false }
        withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) {
            selection = nextIndex
        }
        return true
    }
}
