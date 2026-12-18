internal import Algorithms
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct PageWindow {
    let page: Int
    let pageCount: Int
    let pageSize: Int
    let itemIndices: Range<Int>

    init(page: Int, itemCount: Int, pageSize: Int, pageSizes: Set<Int> = []) {
        let count = max(0, itemCount)
        let size = pageSize > 0 ? pageSize : pageSizes.lazy.filter { $0 > 0 }.min() ?? 1
        self.pageSize = size
        pageCount = count / size + (count % size).signum()
        self.page = min(max(page, 1), max(1, pageCount))
        let start = (self.page - 1) * size
        itemIndices = start..<(start + min(size, count - start))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnyLayout { init(along axis: Axis, spacing: CGFloat) { self = axis == .horizontal ? Self(HStackLayout(spacing: spacing)) : Self(VStackLayout(spacing: spacing)) } }

extension View {
    func correcting<Value: Equatable>(_ value: Binding<Value>, to valid: Value) -> some View {
        onChange(of: value.wrappedValue == valid ? nil : valid, initial: true) { _, correction in
            switch correction {
            case let corrected?: value.wrappedValue = corrected
            case nil: break
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Pagination: View {
    @Binding private var page: Int
    @Binding private var pageSize: Int
    private let itemCount: Int
    private let pageSizes: Set<Int>?

    @Environment(\.theme) private var theme

    public init(page: Binding<Int>, pageCount: Int) {
        _page = page
        _pageSize = .constant(1)
        itemCount = pageCount
        pageSizes = nil
    }

    public init(page: Binding<Int>, itemCount: Int, pageSize: Binding<Int>, pageSizes: Set<Int> = [25, 50, 100]) {
        _page = page
        _pageSize = pageSize
        self.itemCount = max(0, itemCount)
        self.pageSizes = pageSizes.filter { $0 > 0 }
    }

    var window: PageWindow { PageWindow(page: page, itemCount: itemCount, pageSize: pageSize, pageSizes: pageSizes ?? []) }

    public var body: some View {
        let visible = window
        let (current, last, range, capacity) = (visible.page, visible.pageCount, visible.itemIndices, visible.pageSize)

        FlowLayout(spacing: theme.spacing.sm, lineSpacing: theme.spacing.xs) {
            pageSizes.map { _ in range.isEmpty ? Text("0 of \(itemCount)", bundle: .module) : Text("\(range.lowerBound + 1)–\(range.upperBound) of \(itemCount)", bundle: .module) }

            switch last {
            case ...1: EmptyView()
            default:
                let previous = max(1, current - 1)
                let next = current < last ? current + 1 : current
                let nearby = [1, previous, current, next, last].uniqued()
                let pages = nearby.adjacentPairs().flatMap { before, after in after - before == 2 ? [before + 1, after] : [after] }

                FlowLayout(spacing: theme.spacing.xs) {
                    Button(LocalizedStringResource("Previous page", bundle: .module), systemImage: "chevron.backward") { page = previous }.disabled(current == previous)
                    ForEach([1] + pages, id: \.self) { number in
                        number <= 2 || pages.contains(number - 1) ? nil : Text(verbatim: "…").accessibilityHidden(true)
                        Button {
                            page = number
                        } label: {
                            Text(number, format: .number).fontWeight(number == current ? .bold : .regular).accessibilityLabel(Text("Page \(number)", bundle: .module))
                        }.accessibilityAddTraits(number == current ? .isSelected : [])
                    }
                    Button(LocalizedStringResource("Next page", bundle: .module), systemImage: "chevron.forward") { page = next }.disabled(current == next)
                }.labelStyle(.iconOnly).accessibilityElement(children: .contain)
            }

            switch pageSizes {
            case let sizes? where !sizes.isEmpty:
                Picker(
                    selection: Binding(
                        get: { capacity },
                        set: { updated, transaction in
                            let anchor = window.itemIndices.lowerBound
                            $pageSize.transaction(transaction).wrappedValue = updated
                            $page.transaction(transaction).wrappedValue = anchor / window.pageSize + 1
                        })
                ) {
                    ForEach(sizes.union([capacity]).sorted(), id: \.self) { size in Text(size, format: .number).tag(size) }
                } label: {
                    Text("Per page", bundle: .module)
                }
            case _?, nil: EmptyView()
            }
        }.monospacedDigit().correcting($pageSize, to: capacity).correcting($page, to: current)
    }
}

public struct PageIndicator: View {
    @Binding private var page: Int
    private let count: Int
    private let axis: Axis
    private let maxVisibleIndicators: Int

    @Environment(\.theme) private var theme
    @FocusState private var focusedPage: Int?

    public init(page: Binding<Int>, pageCount: Int, axis: Axis = .horizontal, maxVisibleIndicators: Int = 7) {
        _page = page
        count = pageCount
        self.axis = axis
        self.maxVisibleIndicators = max(1, maxVisibleIndicators)
    }

    public var body: some View {
        switch count {
        case ...1: EmptyView()
        default:
            let controls = theme.controls
            let current = min(max(page, 1), count)
            let length = min(maxVisibleIndicators, count)
            let first = min(max(current - length / 2, 1), count - length + 1)
            let last = first + (length - 1)
            let clipped = Set([first, last]).subtracting([1, count])

            AnyLayout(along: axis, spacing: theme.spacing.xxs) {
                ForEach(first...last, id: \.self) { number in
                    let diameter: CGFloat =
                        switch number {
                        case current: controls.pageIndicatorActiveDiameter
                        case _ where clipped.contains(number): controls.pageIndicatorClippedDiameter
                        default: controls.pageIndicatorInactiveDiameter
                        }
                    Button {
                        page = number
                    } label: {
                        Circle().fill(number == current ? theme.colors.accent : theme.colors.secondary).frame(width: diameter, height: diameter).frame(
                            width: controls.pageIndicatorHitTarget, height: controls.pageIndicatorHitTarget
                        ).contentShape(.rect)
                    }.buttonStyle(.plain).focused($focusedPage, equals: number).focusEffectDisabled().focusVisibleRing(isFocused: focusedPage == number, in: Circle()).accessibilityLabel(
                        Text("Page \(number) of \(count)", bundle: .module)
                    ).accessibilityAddTraits(number == current ? .isSelected : [])
                }
            }.accessibilityElement(children: .contain)
        }
    }
}
