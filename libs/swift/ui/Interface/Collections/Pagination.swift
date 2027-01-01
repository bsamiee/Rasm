internal import Color
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Page: Hashable, Codable, Sendable {
    public var number: Int = 1
    public var size: Int = 25

    public func count(of items: Int) -> Int { 1 + (max(1, items) - 1) / max(1, size) }

    public func clamped(to items: Int) -> Self { Self(number: min(max(number, 1), count(of: items)), size: max(1, size)) }

    public func range(in items: Int) -> Range<Int> {
        let page = clamped(to: items)
        let start = (page.number - 1) * page.size
        return (start..<max(0, items)).prefix(page.size)
    }

    public func resized(to size: Int, in items: Int) -> Self { Self(number: range(in: items).lowerBound / max(1, size) + 1, size: size).clamped(to: items) }
}

public struct Pagination: View {
    @Binding private var page: Page

    private let itemCount: Int
    private let sizes: [Int]
    private let neighbors: Int

    @Environment(\.theme.spacing) private var spacing

    public init(_ page: Binding<Page>, itemCount: Int, sizes: [Int] = [25, 50, 100], neighbors: Int = 1) {
        _page = page
        self.itemCount = max(0, itemCount)
        self.sizes = sizes
        self.neighbors = max(0, neighbors)
    }

    public var body: some View {
        let current = page.clamped(to: itemCount)
        let last = current.count(of: itemCount)
        let range = current.range(in: itemCount)
        let choices = Set(sizes.lazy.filter { $0 > 0 }).union([current.size]).sorted()
        FlowLayout(spacing: spacing.sm, lineSpacing: spacing.xs) {
            range.isEmpty ? Text("0 of \(itemCount)", bundle: .module) : Text("\(range.lowerBound + 1)–\(range.upperBound) of \(itemCount)", bundle: .module)
            last > 1 ? numbers(current.number, last: last) : nil
            choices.count > 1
                ? Picker(selection: Binding(get: { current.size }, set: { page = current.resized(to: $0, in: itemCount) })) {
                    ForEach(choices, id: \.self) { size in Text(size, format: .number).tag(size) }
                } label: {
                    Text(.perPage)
                } : nil
        }.monospacedDigit()
    }

    private func numbers(_ current: Int, last: Int) -> some View {
        let lower = current - min(neighbors, current - 1)
        let upper = current + min(neighbors, last - current)
        let inner = (lower - 1 > 2 ? lower : 2)..<(last - upper > 2 ? upper + 1 : last)
        let shown = (inner.lowerBound - 1...inner.upperBound).lazy.map { index in index < inner.lowerBound ? 1 : index == inner.upperBound ? last : index }
        return FlowLayout(spacing: spacing.xs) {
            NavigationDirection.back.button(.previousPage) { page.number = current - 1 }.labelStyle(.iconOnly).disabled(current == 1)
            ForEach(shown, id: \.self) { number in
                let gap = number == inner.lowerBound && inner.lowerBound > 2 || number == last && inner.upperBound < last
                gap ? Text(verbatim: "…").accessibilityHidden(true) : nil
                Button {
                    page.number = number
                } label: {
                    Text(number, format: .number).fontWeight(number == current ? .bold : .regular).accessibilityLabel(Text("Page \(number)", bundle: .module))
                }.accessibilityAddTraits(number == current ? .isSelected : [])
            }
            NavigationDirection.forward.button(.nextPage) { page.number = min(current, last - 1) + 1 }.labelStyle(.iconOnly).disabled(current == last)
        }.accessibilityElement(children: .contain)
    }
}

@MemberwiseInit(.public) public struct PageDot: View {
    @Init(.public) private let isSelected: Bool
    @Init(.public) private let isClipped: Bool

    @Init(.ignore) @Environment(\.theme.controls) private var controls

    public var body: some View {
        let diameter = isSelected ? controls.pageIndicatorActiveDiameter : isClipped ? controls.pageIndicatorClippedDiameter : controls.pageIndicatorInactiveDiameter
        Circle().fill(isSelected ? SolvedColorScheme.Role.accent : .secondary).frame(width: diameter, height: diameter)
    }
}

public struct PageIndicator<Mark: View>: View {
    private struct Movement: Equatable {
        var id = 0
        var distance: CGFloat = 0
        var lap: CGFloat = 0
    }

    @Binding private var page: Int

    private let count: Int
    private let axis: Axis
    private let maximumVisible: Int?
    private let boundary: RovingBoundary
    private let showsArrows: Bool
    private let title: ((Int) -> Text)?
    private let mark: (Int, Bool, Bool) -> Mark

    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled

    @State private var slots: [Int: CGRect] = [:]
    @State private var movement = Movement()
    @State private var heading = 0

    @Namespace private var strip

    public init(
        page: Binding<Int>, count: Int, axis: Axis = .horizontal, maximumVisible: Int? = nil, boundary: RovingBoundary = .clamp, showsArrows: Bool = false, title: ((Int) -> Text)? = nil,
        @ContentBuilder mark: @escaping (_ number: Int, _ isSelected: Bool, _ isClipped: Bool) -> Mark = { _, isSelected, isClipped in PageDot(isSelected: isSelected, isClipped: isClipped) }
    ) {
        _page = page
        (self.count, self.axis, self.maximumVisible) = (max(1, count), axis, maximumVisible)
        (self.boundary, self.showsArrows, self.title, self.mark) = (boundary, showsArrows, title, mark)
    }

    private var current: Int { min(max(page, 1), count) }

    public var body: some View {
        let shown = visible(around: current)
        let gap = theme.spacing.xxs
        let hasArrows = showsArrows && count > 1
        AnyLayout(along: axis, spacing: gap) {
            hasArrows ? arrow(.back) : nil
            AnyLayout(along: axis, spacing: gap) { ForEach(shown, id: \.self) { index in button(index + 1, in: shown) } }.coordinateSpace(.named(strip)).overlay(alignment: .topLeading) {
                (shown.isEmpty ? nil : slots[current - 1 - shown.lowerBound]).map { slot in light(in: slot, among: shown) }
            }
            hasArrows ? arrow(.forward) : nil
        }.onPageMove(along: axis, count: count, step: step(by:)) { turn(to: $0) }.onChange(of: current) { previous, next in
            let mirror: CGFloat = axis == .horizontal && layoutDirection == .rightToLeft ? -1 : 1
            let extent = (0..<shown.count).lazy.compactMap { slots[$0] }.reduce(CGRect.null) { extent, slot in extent.union(slot) }.size
            let lap = CGFloat(heading) * mirror * ((axis == .horizontal ? extent.width : extent.height) + gap)
            let places = [previous, next].compactMap { number in slots[number - 1 - visible(around: number).lowerBound].map { slot in axis == .horizontal ? slot.midX : slot.midY } }
            (movement, heading) = (Movement(id: movement.id + 1, distance: places.count == 2 ? places[0] - places[1] - lap : 0, lap: lap), 0)
        }.accessibilityElement(children: .contain)
    }

    // --- [MARKS]

    private func visible(around number: Int) -> Range<Int> {
        let length = count > 1 ? min(max(1, maximumVisible ?? theme.carousel.maximumVisibleIndicators), count) : 0
        let first = min(max(number - 1 - length / 2, 0), count - length)
        return first..<first + length
    }

    private func button(_ number: Int, in shown: Range<Int>) -> some View {
        let name = title?(number) ?? Text("Page \(number) of \(count)", bundle: .module)
        return Button {
            turn(to: number)
        } label: {
            drawn(number, isSelected: false, in: shown).frame(minWidth: theme.controls.pageIndicatorHitTarget, minHeight: theme.controls.pageIndicatorHitTarget).contentShape(.rect)
        }.buttonStyle(.plain).contentShape(.focusEffect, Capsule()).onGeometryChange(for: CGRect.self) { [strip] proxy in
            proxy.frame(in: .named(strip))
        } action: { slot in
            slots[number - 1 - shown.lowerBound] = slot
        }.help(name).accessibilityLabel(name).accessibilityAddTraits(number == current ? .isSelected : []).accessibilityAdjustableAction { direction in
            _ = isEnabled && step(by: direction == .increment ? 1 : -1)
        }
    }

    private func light(in slot: CGRect, among shown: Range<Int>) -> some View {
        let copy = drawn(current, isSelected: true, in: shown).environment(\.layoutDirection, layoutDirection).frame(width: slot.width, height: slot.height)
        let (movement, spring) = (self.movement, theme.motion.snappy)
        return ZStack {
            copy
            movement.lap == 0 ? nil : copy.offset(CGSize(along: axis, by: movement.lap))
        }.motionKeyframes(initialValue: CGFloat.zero, playback: .trigger(movement.id)) { [axis] view, lead, _ in
            view.offset(CGSize(along: axis, by: lead))
        } keyframes: { lead in
            KeyframeTrack {
                MoveKeyframe(lead + movement.distance)
                SpringKeyframe(0, spring: spring)
            }
        }.offset(x: slot.minX, y: slot.minY).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped().environment(\.layoutDirection, .leftToRight).allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func drawn(_ number: Int, isSelected: Bool, in shown: Range<Int>) -> Mark {
        mark(number, isSelected, (number == shown.lowerBound + 1 && number > 1) || (number == shown.upperBound && number < count))
    }

    private func arrow(_ direction: NavigationDirection) -> some View {
        let back = direction == .back
        return direction.button(back ? .previousPage : .nextPage, along: axis) { step(by: back ? -1 : 1) }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(
            boundary == .clamp && current == (back ? 1 : count))
    }

    // --- [PAGING]

    @discardableResult private func step(by offset: Int) -> Bool {
        let next = RovingFocus.step(in: 1...count, current: current, offset: offset, boundary: boundary) ?? current
        return turn(to: next, heading: (next - current).signum() == -offset.signum() ? offset.signum() : 0)
    }

    @discardableResult private func turn(to number: Int, heading: Int = 0) -> Bool {
        let previous = current
        $page.commit(number)
        let accepted = current
        self.heading = accepted == number && accepted != previous ? heading : 0
        return accepted != previous
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NavigationDirection {
    @MainActor func button(_ title: LocalizedStringResource, along axis: Axis = .horizontal, action: @escaping @MainActor () -> Void) -> some View {
        Button(title, systemImage: self == .back ? axis.paging.previous : axis.paging.next, action: action).help(Text(title))
    }
}

extension View {
    func onPageMove(along axis: Axis, count: Int, step: @escaping @MainActor (Int) -> Bool, turn: @escaping @MainActor (Int) -> Bool) -> some View {
        onRovingMoveCommand(axes: axis.paging.axes) { delta in
            switch delta {
            case .left, .up: step(-1)
            case .right, .down: step(1)
            case .home: turn(1)
            case .end: turn(count)
            case .pageUp, .pageDown: false
            }
        }
    }
}

extension Axis {
    var paging: (axes: Axis.Set, cross: Axis, margins: Edge.Set, previous: String, next: String) {
        switch self {
        case .horizontal: (.horizontal, .vertical, .horizontal, "chevron.backward", "chevron.forward")
        case .vertical: (.vertical, .horizontal, .vertical, "chevron.up", "chevron.down")
        }
    }
}
