internal import Algorithms
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct PageWindow {
    let page: Int
    let pageCount: Int
    let itemIndices: Range<Int>

    init(page: Int, itemCount: Int, pageSize: Int) {
        let (count, size) = (max(0, itemCount), max(1, pageSize))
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
        onChange(of: value.wrappedValue == valid ? nil : valid, initial: true) { _, correction in correction.map { value.wrappedValue = $0 } }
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

    public var body: some View {
        let capacity = pageSize > 0 ? pageSize : pageSizes?.min() ?? 1
        let window = PageWindow(page: page, itemCount: itemCount, pageSize: capacity)
        let (current, last, range) = (window.page, window.pageCount, window.itemIndices)

        FlowLayout(spacing: theme.spacing.sm, lineSpacing: theme.spacing.xs) {
            pageSizes.map { _ in range.isEmpty ? Text("0 of \(itemCount)", bundle: .module) : Text("\(range.lowerBound + 1)–\(range.upperBound) of \(itemCount)", bundle: .module) }

            switch last {
            case ...1: EmptyView()
            default:
                let nearby = Set([1, max(1, current - 1), current, current < last ? current + 1 : current, last]).sorted()
                let pages = nearby.adjacentPairs().flatMap { before, after in after - before == 2 ? [before + 1, after] : [after] }

                FlowLayout(spacing: theme.spacing.xs) {
                    Button(LocalizedStringResource("Previous page", bundle: .module), systemImage: "chevron.backward") { page = current - 1 }.disabled(current == 1)
                    ForEach([1] + pages, id: \.self) { number in
                        number <= 2 || pages.contains(number - 1) ? nil : Text(verbatim: "…").accessibilityHidden(true)
                        Button {
                            page = number
                        } label: {
                            Text(number, format: .number).fontWeight(number == current ? .bold : .regular).accessibilityLabel(Text("Page \(number)", bundle: .module))
                        }.accessibilityAddTraits(number == current ? .isSelected : [])
                    }
                    Button(LocalizedStringResource("Next page", bundle: .module), systemImage: "chevron.forward") { page = current + 1 }.disabled(current == last)
                }.labelStyle(.iconOnly).accessibilityElement(children: .contain)
            }

            switch pageSizes {
            case let sizes? where !sizes.isEmpty:
                Picker(
                    selection: Binding(
                        get: { capacity },
                        set: { updated in
                            page = range.lowerBound / max(1, updated) + 1
                            pageSize = updated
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

    @Environment(\.theme) private var theme

    public init(page: Binding<Int>, pageCount: Int, axis: Axis = .horizontal) {
        _page = page
        count = pageCount
        self.axis = axis
    }

    public var body: some View {
        switch count {
        case ...1: EmptyView()
        default:
            let current = min(max(page, 1), count)
            let length = min(7, count)
            let first = min(max(current - length / 2, 1), (count - length + 1))
            let last = first + (length - 1)
            let clipped = Set([first, last]).subtracting([1, count])

            AnyLayout(along: axis, spacing: theme.spacing.xxs) {
                ForEach(first...last, id: \.self) { number in
                    let diameter: CGFloat =
                        switch number {
                        case current: 9
                        case _ where clipped.contains(number): 4
                        default: 7
                        }
                    Button {
                        page = number
                    } label: {
                        Circle().fill(number == current ? theme.colors.accent : theme.colors.secondary).frame(width: diameter, height: diameter).frame(width: 22, height: 22).contentShape(.rect)
                    }.buttonStyle(.plain).accessibilityLabel(Text("Page \(number) of \(count)", bundle: .module)).accessibilityAddTraits(number == current ? .isSelected : [])
                }
            }.accessibilityElement(children: .contain)
        }
    }
}
