internal import Algorithms
internal import Color
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Page: Equatable, Hashable, Codable, Sendable {
    public var number: Int = 1
    public var size: Int = 25

    public func count(of items: Int) -> Int { max(1, (max(0, items) + max(1, size) - 1) / max(1, size)) }

    public func clamped(to items: Int) -> Self { Self(number: min(max(number, 1), count(of: items)), size: max(1, size)) }

    public func range(in items: Int) -> Range<Int> {
        let page = clamped(to: items)
        let start = (page.number - 1) * page.size
        return start..<min(start + page.size, max(0, items))
    }

    public func resized(to size: Int, in items: Int) -> Self { Self(number: range(in: items).lowerBound / max(1, size) + 1, size: size).clamped(to: items) }
}

public struct Pagination: View {
    @Binding private var page: Page
    private let itemCount: Int
    private let sizes: [Int]

    @Environment(\.theme) private var theme

    public init(_ page: Binding<Page>, itemCount: Int, sizes: [Int] = [25, 50, 100]) {
        _page = page
        self.itemCount = max(0, itemCount)
        self.sizes = sizes
    }

    public var body: some View {
        let current = page.clamped(to: itemCount)
        let last = current.count(of: itemCount)
        let range = current.range(in: itemCount)
        FlowLayout(spacing: theme.spacing.sm, lineSpacing: theme.spacing.xs) {
            range.isEmpty ? Text("0 of \(itemCount)", bundle: .module) : Text("\(range.lowerBound + 1)–\(range.upperBound) of \(itemCount)", bundle: .module)
            last > 1 ? numbers(current.number, last: last) : nil
            sizes.count > 1
                ? Picker(selection: Binding(get: { current.size }, set: { page = current.resized(to: $0, in: itemCount) })) {
                    ForEach(Set(sizes + [current.size]).sorted(), id: \.self) { size in Text(size, format: .number).tag(size) }
                } label: {
                    Text("Per page", bundle: .module)
                } : nil
        }.monospacedDigit()
    }

    private func numbers(_ current: Int, last: Int) -> some View {
        let nearby = [1, max(1, current - 1), current, min(last, current + 1), last].uniqued()
        let shown = [1] + nearby.adjacentPairs().flatMap { before, after in after - before == 2 ? [before + 1, after] : [after] }
        return FlowLayout(spacing: theme.spacing.xs) {
            Button(LocalizedStringResource("Previous page", bundle: .module), systemImage: "chevron.backward") { page.number = current - 1 }.disabled(current == 1).help(
                Text("Previous page", bundle: .module))
            ForEach(shown, id: \.self) { number in
                let (weight, traits) = number == current ? (Font.Weight.bold, AccessibilityTraits.isSelected) : (.regular, [])
                number == 1 || shown.contains(number - 1) ? nil : Text(verbatim: "…").accessibilityHidden(true)
                Button {
                    page.number = number
                } label: {
                    Text(number, format: .number).fontWeight(weight).accessibilityLabel(Text("Page \(number)", bundle: .module))
                }.accessibilityAddTraits(traits)
            }
            Button(LocalizedStringResource("Next page", bundle: .module), systemImage: "chevron.forward") { page.number = current + 1 }.disabled(current == last).help(
                Text("Next page", bundle: .module))
        }.labelStyle(.iconOnly).accessibilityElement(children: .contain)
    }
}

public struct PageIndicator: View {
    @Binding private var page: Int
    private let count: Int
    private let axis: Axis
    private let maximumVisible: Int

    @Environment(\.theme) private var theme

    public init(page: Binding<Int>, count: Int, axis: Axis = .horizontal, maximumVisible: Int = 7) {
        _page = page
        self.count = count
        self.axis = axis
        self.maximumVisible = max(1, maximumVisible)
    }

    public var body: some View {
        let controls = theme.controls
        let current = min(max(page, 1), max(1, count))
        let length = min(maximumVisible, count)
        let first = min(max(current - length / 2, 1), max(1, count - length + 1))
        let clipped = Set([first, first + length - 1]).subtracting([1, count])
        AnyLayout(along: axis, spacing: theme.spacing.xxs) {
            ForEach(count > 1 ? Array(first..<(first + length)) : [], id: \.self) { number in
                let mark: (diameter: CGFloat, role: SolvedColorScheme.Role, traits: AccessibilityTraits) =
                    switch number {
                    case current: (controls.pageIndicatorActiveDiameter, .accent, .isSelected)
                    case _ where clipped.contains(number): (controls.pageIndicatorClippedDiameter, .secondary, [])
                    default: (controls.pageIndicatorInactiveDiameter, .secondary, [])
                    }
                Button {
                    page = number
                } label: {
                    Circle().fill(mark.role).frame(width: mark.diameter, height: mark.diameter).frame(width: controls.pageIndicatorHitTarget, height: controls.pageIndicatorHitTarget).contentShape(
                        .rect)
                }.buttonStyle(.plain).contentShape(.focusEffect, Circle()).accessibilityLabel(Text("Page \(number) of \(count)", bundle: .module)).accessibilityAddTraits(mark.traits)
            }
        }.accessibilityElement(children: .contain)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnyLayout { init(along axis: Axis, spacing: CGFloat) { self = axis == .horizontal ? Self(HStackLayout(spacing: spacing)) : Self(VStackLayout(spacing: spacing)) } }
