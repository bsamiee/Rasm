internal import CoreFoundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

private struct BreadcrumbCapacity: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let sizes = subviews.map { subview in subview.sizeThatFits(.unspecified) }
        let width = sizes.first?.width ?? 0
        return CGSize(width: min(width, proposal.width ?? width), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: .unspecified)
        }
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct BreadcrumbPath<Item: Identifiable>: View {
    // --- [CONFIGURATION]

    private let path: [Item]
    private let title: KeyPath<Item, String>
    private let overflowLabel: Text
    private let onSelect: (ArraySlice<Item>) -> Void

    public init(
        _ path: [Item],
        title: KeyPath<Item, String>,
        overflowLabel: Text,
        onSelect: @escaping (ArraySlice<Item>) -> Void,
    ) {
        self.path = path
        self.title = title
        self.overflowLabel = overflowLabel
        self.onSelect = onSelect
    }

    // --- [CONTENT]

    private struct Ancestor: Identifiable {
        struct ID: Hashable {
            let item: Item.ID
            let occurrence: Int
        }

        let item: Item
        let index: Int
        let occurrence: Int

        var id: ID { ID(item: item.id, occurrence: occurrence) }
    }

    private enum Target: Hashable {
        case ancestor(Ancestor.ID)
        case overflow
    }

    private enum Segment: Identifiable {
        case ancestor(Ancestor)
        case overflow(ArraySlice<Ancestor>)

        var id: Target {
            switch self {
                case .ancestor(let ancestor): .ancestor(ancestor.id)
                case .overflow: .overflow
            }
        }
    }

    @State private var collapsedCount = 0
    @ScaledMetric(relativeTo: .caption2) private var spacing: CGFloat = 6

    private var ancestors: [Ancestor] {
        var occurrences: [Item.ID: Int] = [:]
        return path.dropLast().enumerated().map { index, item in
            let occurrence = occurrences[item.id, default: 0]
            occurrences[item.id] = occurrence + 1
            return Ancestor(item: item, index: index, occurrence: occurrence)
        }
    }

    public var body: some View {
        if let current = path.last {
            let ancestors = self.ancestors
            let identities = ancestors.map(\.id)
            let ideal = Width.ideal(identities)
            let middle = ancestors.dropFirst()
            let hidden = middle.prefix(collapsedCount)
            let segments =
                ancestors.prefix(1).map(Segment.ancestor)
                + (hidden.isEmpty ? [] : [.overflow(hidden)])
                + middle.dropFirst(hidden.count).map(Segment.ancestor)
            let targets = segments.map(\.id)

            measured(sizingRow(current: current, ancestors: ancestors, ideal: ideal), as: .available)
                .overlay(alignment: .leading) {
                    HStack(spacing: spacing) {
                        ForEach(segments) { segment in
                            control(segment, targets: targets)
                                .layoutPriority(segment.id == targets.first ? 1 : 0)
                            separator
                        }
                        label(current)
                            .truncationMode(.middle)
                            .accessibilityValue(Text("Current", bundle: .module))
                    }
                }
                .lineLimit(1)
                .onPreferenceChange(Widths.self) { widths in
                    guard let idealWidth = widths[ideal] else { return }
                    let count = collapseCount(widths, ideal: idealWidth, in: middle)
                    if count != collapsedCount { collapsedCount = count }
                }
                .onChange(of: FocusPresentation(targets: targets, hidden: identities[hidden.indices], focused: focused), restoreFocus)
        }
    }

    private func label(_ item: Item) -> Text {
        Text(verbatim: item[keyPath: title])
    }

    private var separator: some View {
        Image(systemName: "chevron.forward")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private func link(_ ancestor: Ancestor) -> some View {
        action(ancestor).buttonStyle(.borderless)
    }

    private func action(_ ancestor: Ancestor) -> Button<Text> {
        Button {
            onSelect(path[...ancestor.index])
        } label: {
            label(ancestor.item)
        }
    }

    private func overflow(_ ancestors: ArraySlice<Ancestor>) -> some View {
        Menu {
            ForEach(ancestors) { ancestor in action(ancestor) }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(overflowLabel)
    }

    // --- [SIZING]

    @Environment(\.pixelLength) private var pixelLength

    private enum Width: Hashable {
        case available
        case ideal([Ancestor.ID])
        case ancestor(Ancestor.ID)
        case separator
        case overflow
    }

    private enum Widths: PreferenceKey {
        static var defaultValue: [Width: CGFloat] { [:] }

        static func reduce(value: inout [Width: CGFloat], nextValue: () -> [Width: CGFloat]) {
            value.merge(nextValue(), uniquingKeysWith: { _, width in width })
        }
    }

    private func sizingRow(current: Item, ancestors: [Ancestor], ideal: Width) -> some View {
        BreadcrumbCapacity {
            measured(
                HStack(spacing: spacing) {
                    ForEach(ancestors) { ancestor in
                        measured(link(ancestor), as: .ancestor(ancestor.id))
                        separator
                    }
                    label(current)
                },
                as: ideal,
            )
            if ancestors.count > 1 {
                measured(overflow(ancestors[...]), as: .overflow)
                measured(separator, as: .separator)
            }
        }
        .hidden()
        .accessibilityHidden(true)
    }

    private func measured(_ view: some View, as width: Width) -> some View {
        view.background {
            GeometryReader { geometry in
                Color.clear.preference(key: Widths.self, value: [width: geometry.size.width])
            }
        }
    }

    private func collapseCount(_ widths: [Width: CGFloat], ideal: CGFloat, in middle: ArraySlice<Ancestor>) -> Int {
        guard let available = widths[.available], ideal > available + pixelLength,
            let separator = widths[.separator], let overflow = widths[.overflow]
        else { return 0 }

        let gap = separator + 2 * spacing
        var candidate = ideal + overflow + gap
        for (offset, ancestor) in middle.enumerated() {
            guard let width = widths[.ancestor(ancestor.id)] else { return 0 }
            candidate -= width + gap
            if candidate <= available { return offset + 1 }
        }
        return candidate < ideal ? middle.count : 0
    }

    // --- [FOCUS]

    private struct FocusPresentation: Equatable {
        let targets: [Target]
        let hidden: ArraySlice<Ancestor.ID>
        let focused: Target?
    }

    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focused: Target?
    @State private var overflowOrigin: Ancestor.ID?

    private func control(_ segment: Segment, targets: [Target]) -> some View {
        Group {
            switch segment {
                case .ancestor(let ancestor): link(ancestor)
                case .overflow(let ancestors): overflow(ancestors)
            }
        }
        .focused($focused, equals: segment.id)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard focused == segment.id, press.modifiers.isDisjoint(with: [.shift, .control, .option, .command]) else {
                return .ignored
            }
            let forward: KeyEquivalent = layoutDirection == .leftToRight ? .rightArrow : .leftArrow
            let next = SelectionNavigation.step(
                in: targets,
                current: segment.id,
                offset: press.key == forward ? 1 : -1,
                boundary: .clamp,
            )
            guard let next, next != segment.id else { return .ignored }
            focused = next
            return .handled
        }
    }

    private func restoreFocus(from previous: FocusPresentation, to current: FocusPresentation) {
        if let focused, case .ancestor = focused, current.targets.contains(focused) { overflowOrigin = nil }
        guard let gone = previous.focused, !current.targets.contains(gone), focused == nil || focused == gone else { return }

        switch gone {
            case .ancestor(let id) where current.hidden.contains(id):
                overflowOrigin = id
                focused = .overflow
            case .overflow:
                let available = Set(current.targets)
                let origin = overflowOrigin.map(Target.ancestor).flatMap { available.contains($0) ? $0 : nil }
                let restored = previous.hidden.lazy.map(Target.ancestor).first(where: available.contains)
                overflowOrigin = nil
                focused = origin ?? restored ?? current.targets.last
            case .ancestor:
                break
        }
    }
}
