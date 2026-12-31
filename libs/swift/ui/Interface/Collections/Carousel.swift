internal import Algorithms
internal import Clocks
internal import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
public import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CarouselMetrics: Codable, Hashable, Sendable {
    public var spacing: CGFloat = 8
    public var maximumVisibleIndicators: Int = 7
    public var peek: CGFloat = 0
    public var neighborScale: CGFloat = 1
    public var neighborOpacity: Double = 1
}

@MemberwiseInit(.public) public struct CarouselControls: OptionSet, Hashable, Sendable {
    public static let arrows = Self(rawValue: 1)
    public static let indicator = Self(rawValue: 2)
    public static let playback = Self(rawValue: 4)
    public static let all: Self = [.arrows, .indicator, .playback]

    public let rawValue: Int
}

@MainActor @Observable public final class PagePosition {
    public internal(set) var value = 0.0

    public init() {}

    nonisolated static func value(at distance: CGFloat, in length: CGFloat, spacing: CGFloat, count: Int, laps: Int) -> Double {
        let stride = Double(length + spacing) / max(1, Double(count) * Double(laps))
        let position = stride > 0 ? Double(distance) / stride : 0
        return laps > 1 && count > 0 ? position.truncatingRemainder(dividingBy: Double(count)) : position
    }
}

struct PageStrip<Item: Identifiable> where Item.ID: Sendable {
    struct Stop: Hashable, Sendable {
        let lap: Int
        let id: Item.ID
    }

    struct Page: Identifiable {
        let id: Stop
        let item: Item
    }

    let items: IdentifiedArrayOf<Item>
    let laps: Int

    init(_ items: some RandomAccessCollection<Item>, wraps: Bool, reach: Int = 1) {
        self.items = IdentifiedArray(items, uniquingIDsWith: { first, _ in first })
        let count = self.items.count
        let sides = wraps && count > 1 ? 1 + (max(1, reach) - 1) / count : 0
        laps = 1 + 2 * min(sides, (Int.max / max(1, count) - 1) / 2)
    }

    var pages: some RandomAccessCollection<Page> { product(0..<laps, items).lazy.map { lap, item in Page(id: Stop(lap: lap, id: item.id), item: item) } }

    func resting(_ stop: Stop) -> Stop { Stop(lap: laps / 2, id: stop.id) }

    func stop(for id: Item.ID?, nearest held: Stop?) -> Stop? {
        let origin = held.flatMap { held in items.index(id: held.id).map { (lap: min(held.lap, laps - 1), index: $0) } }
        let target = id.flatMap(items.index(id:)) ?? origin?.index ?? items.indices.first
        return target.map { target in
            let lap = origin?.lap ?? laps / 2
            let delta = target - (origin?.index ?? target)
            let neighbor = lap - delta.signum()
            let direct = (abs(delta), abs(lap - laps / 2))
            let wrapped = (items.count - abs(delta), abs(neighbor - laps / 2))
            return Stop(lap: wrapped < direct && (0..<laps).contains(neighbor) ? neighbor : lap, id: items[target].id)
        }
    }

    func stop(_ offset: Int, from stop: Stop) -> Stop? {
        items.index(id: stop.id).flatMap { index in
            let count = Int128(items.count)
            let next = Int128(stop.lap) * count + Int128(index) + Int128(offset)
            let id = items[Int((next % count + count) % count)].id
            return switch ((0..<Int128(laps) * count).contains(next), laps > 1) {
            case (true, _): Stop(lap: Int(next / count), id: id)
            case (false, true): Stop(lap: laps / 2, id: id)
            case (false, false): nil
            }
        }
    }
}

public struct Carousel<Item: Identifiable, Content: View>: View where Item.ID: Sendable {
    private struct Advance: Equatable {
        let from: PageStrip<Item>.Stop
        let destination: PageStrip<Item>.Stop
        let interval: Duration
    }

    private let strip: PageStrip<Item>
    private let axis: Axis
    private let interval: Duration?
    private let content: (Item) -> Content
    private let controls: CarouselControls
    private let given: Binding<Item.ID?>?
    private let position: PagePosition?

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityVoiceOverEnabled) private var isSpoken
    @Environment(\.accessibilityPlayAnimatedImages) private var playsMotion
    @Environment(\.continuousClock) private var clock

    @FocusState private var isFocused: Bool

    @State private var isHovered = false
    @State private var isScrolling = false
    @State private var isPlaying = true
    @State private var chosen: Item.ID?
    @State private var held: PageStrip<Item>.Stop?

    public init(
        _ items: some RandomAccessCollection<Item>, selection: Binding<Item.ID?>? = nil, position: PagePosition? = nil, axis: Axis = .horizontal, boundary: RovingBoundary = .clamp,
        advancingEvery interval: Duration? = nil, controls: CarouselControls = .all, bufferedPages: Int = 12, @ContentBuilder content: @escaping (Item) -> Content
    ) {
        self.interval = interval.flatMap { interval in interval > .zero ? interval : nil }
        strip = PageStrip(items, wraps: boundary == .wrap || self.interval != nil, reach: bufferedPages)
        self.axis = axis
        self.controls = controls
        self.content = content
        self.position = position
        given = selection
    }

    private var selection: Binding<Item.ID?> { given ?? $chosen }
    private var current: PageStrip<Item>.Stop? { strip.stop(for: selection.wrappedValue, nearest: held) }
    private var index: Int { current.flatMap { stop in strip.items.index(id: stop.id) } ?? 0 }

    // --- [RENDERING]

    public var body: some View {
        let shown = current
        let count = strip.items.count
        let next = advance(from: shown)
        AnyLayout(along: axis.paging.cross, spacing: theme.spacing.sm) {
            scroller(at: shown).accessibilityScrollAction { edge in turn(to: page(edge == .top || edge == .leading ? -1 : 1)) }.accessibilityScrollStatus(
                Text("Page \(index + 1) of \(count)", bundle: .module), isEnabled: count > 1)
            let showsIndicator = controls.contains(.indicator)
            let showsPlayback = interval != nil && controls.contains(.playback)
            count > 1 && (showsIndicator || showsPlayback)
                ? HStack(spacing: theme.spacing.xs) {
                    showsIndicator
                        ? PageIndicator(
                            page: Binding(get: { index + 1 }, set: { page in turn(to: stop(at: page - 1)) }), count: count, axis: axis, maximumVisible: theme.carousel.maximumVisibleIndicators,
                            boundary: strip.laps > 1 ? .wrap : .clamp) : nil
                    showsPlayback ? playback : nil
                } : nil
        }.onHoverIntent { isHovered = $0 }.task(id: next) {
            do {
                try await clock.sleep(for: next?.interval ?? .zero)
                try Task.checkCancellation()
            } catch { return }
            turn(to: next == advance(from: current) ? next?.destination : nil)
        }.accessibilityElement(children: .contain)
    }

    private var playback: some View {
        let (title, symbol) = isPlaying ? (LocalizedStringResource.pause, "pause.fill") : (.play, "play.fill")
        return Button(title, systemImage: symbol) { isPlaying.toggle() }.labelStyle(.iconOnly).buttonStyle(.borderless).help(Text(title))
    }

    private var arrows: some View {
        let isVisible = isEnabled && strip.items.count > 1 && (isHovered || isFocused)
        return AnyLayout(along: axis, spacing: theme.spacing.sm) {
            PageArrow(offset: -1, axis: axis) { turn(to: page(-1)) }.disabled(page(-1) == nil)
            Spacer(minLength: 0)
            PageArrow(offset: 1, axis: axis) { turn(to: page(1)) }.disabled(page(1) == nil)
        }.padding(theme.spacing.sm).disabled(!isVisible).opacity(isVisible ? 1 : 0).allowsHitTesting(isVisible).accessibilityHidden(!isVisible).motionAnimation(
            .snappy, value: isVisible, fallback: .fade)
    }

    private func scroller(at stop: PageStrip<Item>.Stop?) -> some View {
        let metrics = theme.carousel
        let spacing = metrics.spacing.nonnegativeFinite ?? theme.spacing.sm
        let paging = axis.paging
        let (count, laps) = (strip.items.count, strip.laps)
        return ScrollView(paging.axes) {
            switch axis {
            case .horizontal: LazyHStack(spacing: spacing) { pages(in: stop?.lap) }.scrollTargetLayout()
            case .vertical: LazyVStack(spacing: spacing) { pages(in: stop?.lap) }.scrollTargetLayout()
            }
        }.contentMargins(paging.margins, metrics.peek.nonnegativeFinite ?? 0, for: .scrollContent).scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne)).scrollPosition(
            id: Binding(get: { stop }, set: { shown in show(shown) })
        ).scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: paging.axes).focusable(isEnabled && count > 1).focused($isFocused).onRovingMoveCommand(axes: paging.axes, perform: move)
            .onScrollGeometryChange(for: Double.self) { [axis, direction] geometry in
                let (start, length): (Edge, CGFloat) = axis == .horizontal ? (.leading, geometry.contentSize.width) : (.top, geometry.contentSize.height)
                return PagePosition.value(at: geometry.distance(to: start, layoutDirection: direction), in: length, spacing: spacing, count: count, laps: laps)
            } action: { _, value in
                position?.value = value
            }.onScrollPhaseChange { _, phase in
                isScrolling = phase.isScrolling
                withTransaction(\.disablesAnimations, true) { held = phase == .idle ? current.map(strip.resting) : held }
            }.overlay { controls.contains(.arrows) ? arrows : nil }
    }

    private func pages(in lap: Int?) -> some View {
        let metrics = theme.carousel
        return ForEach(strip.pages) { page in
            content(page.item).containerRelativeFrame(axis.paging.axes).motionScrollTransition(axis: axis, fallback: .cut) { view, phase in
                let (scale, opacity) = phase.isIdentity ? (1, 1) : (metrics.neighborScale.nonnegativeFinite ?? 1, min(1, metrics.neighborOpacity.nonnegativeFinite ?? 1))
                return view.scaleEffect(scale).opacity(opacity)
            }.accessibilityHidden(page.id.lap != lap)
        }
    }

    // --- [PAGING]

    private func advance(from current: PageStrip<Item>.Stop?) -> Advance? {
        let isHeld = !isPlaying || isHovered || isFocused || isScrolling || isSpoken || !playsMotion || renderActivity.isPaused || !motionPolicy.permitsMotion
        return switch (current, interval) {
        case (let stop?, let interval?) where isEnabled && !isHeld && strip.items.count > 1: strip.stop(1, from: stop).map { Advance(from: stop, destination: $0, interval: interval) }
        default: nil
        }
    }

    private func page(_ offset: Int) -> PageStrip<Item>.Stop? { current.flatMap { stop in strip.stop(offset, from: stop) } }
    private func stop(at index: Int) -> PageStrip<Item>.Stop? { strip.items.indices.contains(index) ? strip.stop(for: strip.items[index].id, nearest: current) : nil }

    private func show(_ stop: PageStrip<Item>.Stop?) {
        let target = stop.flatMap { stop in strip.items[id: stop.id] == nil ? nil : stop }
        selection.commit(target?.id ?? selection.wrappedValue)
        let accepted = selection.wrappedValue
        held = strip.stop(for: accepted, nearest: target?.id == accepted ? target : held)
    }

    @discardableResult private func turn(to stop: PageStrip<Item>.Stop?) -> Bool {
        let previous = current?.id
        return stop.map { next in
            withAnimation(theme.motion.animation(.snappy, policy: motionPolicy, fallback: .cut)) { show(next) }
            return current?.id != previous
        } ?? false
    }

    private func move(_ delta: RovingDelta) -> Bool {
        switch delta {
        case .left, .up: turn(to: page(-1))
        case .right, .down: turn(to: page(1))
        case .home: turn(to: stop(at: 0))
        case .end: turn(to: stop(at: strip.items.count - 1))
        case .pageUp, .pageDown: false
        }
    }
}
