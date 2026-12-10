internal import Algorithms
internal import Appearance
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PageWindow: Equatable, Hashable, Sendable {
    public let page: Int
    public let pageCount: Int
    public let itemIndices: Range<Int>

    public init(page: Int, itemCount: Int, pageSize: Int) {
        let count = max(0, itemCount)
        let size = max(1, pageSize)
        let division = count.quotientAndRemainder(dividingBy: size)
        let last = division.quotient + (division.remainder == 0 ? 0 : 1)
        let current = min(max(1, page), max(1, last))
        let start = (current - 1) * size
        self.page = current
        pageCount = last
        itemIndices = start..<(start + min(size, count - start))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Pagination: View {
    private enum Source {
        case pages(Int)
        case items(count: Int, pageSize: Binding<Int>, choices: [Int])
    }

    private struct Request: Equatable {
        let page: Int
        let count: Int
        let pageSize: Int
        let defaultPageSize: Int

        var capacity: Int { pageSize > 0 ? pageSize : defaultPageSize }
        var window: PageWindow { PageWindow(page: page, itemCount: count, pageSize: capacity) }
    }

    private enum Slot: Hashable {
        case page(Int)
        case gap(after: Int)
    }

    @Binding private var page: Int
    private let source: Source

    public init(page: Binding<Int>, pageCount: Int) {
        _page = page
        source = .pages(max(0, pageCount))
    }

    public init(
        page: Binding<Int>,
        itemCount: Int,
        pageSize: Binding<Int>,
        pageSizes: [Int] = [25, 50, 100],
    ) {
        _page = page
        source = .items(
            count: max(0, itemCount),
            pageSize: pageSize,
            choices: Set(pageSizes.filter { size in size > 0 }).sorted(),
        )
    }

    private var request: Request {
        switch source {
            case .pages(let count):
                Request(page: page, count: count, pageSize: 1, defaultPageSize: 1)
            case .items(let count, let size, let choices):
                Request(page: page, count: count, pageSize: size.wrappedValue, defaultPageSize: choices.first ?? 1)
        }
    }

    public var body: some View {
        let currentRequest = request
        let window = currentRequest.window

        FlowLayout(spacing: 8, lineSpacing: 6) {
            if case .items(let count, _, _) = source {
                let range = window.itemIndices
                if range.isEmpty {
                    Text("0 of \(count)", bundle: .module)
                } else {
                    Text("\(range.lowerBound + 1)–\(range.upperBound) of \(count)", bundle: .module)
                }
            }
            if window.pageCount > 1 {
                navigation(window)
            }
            if case .items(_, let size, let choices) = source, !choices.isEmpty {
                sizePicker(size, choices: choices)
            }
        }
        .monospacedDigit()
        .onChange(of: currentRequest, initial: true) {
            if case .items(_, let size, _) = source, currentRequest.pageSize != currentRequest.capacity {
                size.wrappedValue = currentRequest.capacity
            }
            let clampedPage = request.window.page
            if page != clampedPage { page = clampedPage }
        }
    }

    private func sizePicker(_ size: Binding<Int>, choices: [Int]) -> some View {
        let capacity = request.capacity
        let options = choices.contains(capacity) ? choices : (choices + [capacity]).sorted()
        let selection = Binding(
            get: { request.capacity },
            set: { choice, transaction in size.transaction(transaction).wrappedValue = choice },
        )
        return Picker(selection: selection) {
            ForEach(options, id: \.self) { choice in
                Text(choice, format: .number).tag(choice)
            }
        } label: {
            Text("Per page", bundle: .module)
        }
    }

    private func navigation(_ window: PageWindow) -> some View {
        let current = window.page
        let count = window.pageCount
        let previous = max(1, current - 1)
        let next = current < count ? current + 1 : current
        let visible = Set([1, count, previous, current, next]).sorted()
        let slots = visible.adjacentPairs().reduce(into: [Slot.page(1)]) { slots, pair in
            let (before, number) = pair
            switch number - before {
                case 1: break
                case 2: slots.append(.page(before + 1))
                default: slots.append(.gap(after: before))
            }
            slots.append(.page(number))
        }

        return FlowLayout(spacing: 4) {
            Button {
                page = previous
            } label: {
                Image(systemName: "chevron.backward")
                    .accessibilityLabel(Text("Previous page", bundle: .module))
            }
            .disabled(previous == current)

            ForEach(slots, id: \.self) { slot in
                switch slot {
                    case .page(let number):
                        Button {
                            page = number
                        } label: {
                            Text(number, format: .number)
                                .fontWeight(number == current ? .bold : .regular)
                                .accessibilityLabel(Text("Page \(number)", bundle: .module))
                        }
                        .accessibilityAddTraits(number == current ? .isSelected : [])
                    case .gap:
                        Text(verbatim: "…").accessibilityHidden(true)
                }
            }

            Button {
                page = next
            } label: {
                Image(systemName: "chevron.forward")
                    .accessibilityLabel(Text("Next page", bundle: .module))
            }
            .disabled(next == current)
        }
        .accessibilityElement(children: .contain)
    }
}

public struct PageIndicator: View {
    @Binding private var page: Int
    private let count: Int
    private let axis: Axis

    @Environment(\.theme) private var theme

    public init(page: Binding<Int>, pageCount: Int, axis: Axis = .horizontal) {
        _page = page
        count = max(0, pageCount)
        self.axis = axis
    }

    public var body: some View {
        let current = min(max(1, page), max(1, count))
        Group {
            if count > 1 {
                let length = min(7, count)
                let first = min(max(1, current - length / 2), count - length + 1)
                let last = first + (length - 1)
                let layout =
                    switch axis {
                        case .horizontal: AnyLayout(HStackLayout(spacing: 2))
                        case .vertical: AnyLayout(VStackLayout(spacing: 2))
                    }
                layout {
                    ForEach(first...last, id: \.self) { number in
                        let isCurrent = number == current
                        let isEdge = (number == first && first > 1) || (number == last && last < count)
                        let diameter: CGFloat =
                            switch (isCurrent, isEdge) {
                                case (true, _): 9
                                case (false, true): 4
                                case (false, false): 7
                            }
                        Button {
                            page = number
                        } label: {
                            Circle()
                                .fill(isCurrent ? theme.colors.accent : theme.colors.secondary)
                                .frame(width: diameter, height: diameter)
                                .frame(width: 22, height: 22)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Page \(number) of \(count)", bundle: .module))
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
    }
}
