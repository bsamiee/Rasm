internal import Algorithms
internal import Clocks
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CarouselMetrics: Codable, Hashable, Sendable {
    public var spacing: CGFloat = 12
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

public struct Carousel<Item: Identifiable, Content: View>: View where Item.ID: Sendable {
    private struct Advance: Equatable {
        let from: Item.ID
        let interval: Duration
    }

    private let items: [Item]
    private let axis: Axis
    private let boundary: RovingBoundary
    private let interval: Duration?
    private let content: (Item) -> Content
    private let controls: CarouselControls
    private let given: Binding<Item.ID?>?

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityVoiceOverEnabled) private var isSpoken
    @Environment(\.accessibilityPlayAnimatedImages) private var playsMotion
    @Environment(\.continuousClock) private var clock
    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @State private var isScrolling = false
    @State private var isPlaying = true
    @State private var chosen: Item.ID?

    public init(
        _ items: some RandomAccessCollection<Item>, selection: Binding<Item.ID?>? = nil, axis: Axis = .horizontal, boundary: RovingBoundary = .clamp, advancingEvery interval: Duration? = nil,
        controls: CarouselControls = .all, @ContentBuilder content: @escaping (Item) -> Content
    ) {
        self.items = items.uniqued(on: \.id)
        self.axis = axis
        self.boundary = boundary
        self.interval = interval.flatMap { interval in interval > .zero ? interval : nil }
        self.controls = controls
        self.content = content
        given = selection
    }

    private var selection: Binding<Item.ID?> { given ?? $chosen }

    public var body: some View {
        let metrics = theme.carousel
        let paging = axis.paging
        let index = items.firstIndex { $0.id == selection.wrappedValue } ?? 0
        AnyLayout(along: paging.cross, spacing: theme.spacing.sm) {
            ScrollView(paging.axes) {
                switch axis {
                case .horizontal: LazyHStack(spacing: metrics.spacing) { pages }.scrollTargetLayout()
                case .vertical: LazyVStack(spacing: metrics.spacing) { pages }.scrollTargetLayout()
                }
            }.contentMargins(paging.margins, metrics.peek, for: .scrollContent).scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne)).scrollPosition(id: selection).scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: paging.axes).focusable(isEnabled && items.count > 1).focused($isFocused).onRovingMoveCommand(axes: paging.axes, perform: move)
                .onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling }.onHoverIntent { isHovered = $0 }.overlay { controls.contains(.arrows) ? arrows : nil }.accessibilityScrollAction {
                    edge in turn(by: edge == .top || edge == .leading ? -1 : 1)
                }.accessibilityScrollStatus(Text("Page \(index + 1) of \(items.count)", bundle: .module), isEnabled: items.count > 1)
            HStack(spacing: theme.spacing.xs) {
                controls.contains(.indicator) ? PageIndicator(page: Binding(get: { index + 1 }, set: { page in select(items[page - 1].id) }), count: items.count, axis: axis) : nil
                interval == nil || !controls.contains(.playback) ? nil : playback
            }
        }.task(id: advance(from: items.isEmpty ? nil : items[index].id)) {
            switch advance(from: items.isEmpty ? nil : items[index].id) {
            case let next? where (try? await clock.sleep(for: next.interval)) != nil: turn(by: 1, wrapping: true)
            case .some, nil: break
            }
        }.accessibilityElement(children: .contain)
    }

    private var pages: some View {
        let metrics = theme.carousel
        return ForEach(items) { item in
            content(item).containerRelativeFrame(axis.paging.axes).scrollTransition(axis: axis) { page, phase in
                let (scale, opacity) = phase.isIdentity ? (1, 1) : (metrics.neighborScale, metrics.neighborOpacity)
                return page.scaleEffect(scale).opacity(opacity)
            }
        }
    }

    private var playback: some View {
        let (title, symbol) = isPlaying ? (LocalizedStringResource.pause, "pause.fill") : (.play, "play.fill")
        return Button(title, systemImage: symbol) { isPlaying.toggle() }.labelStyle(.iconOnly).buttonStyle(.borderless).help(Text(title))
    }

    private var arrows: some View {
        let isVisible = isEnabled && items.count > 1 && (isHovered || isFocused)
        return AnyLayout(along: axis, spacing: theme.spacing.sm) {
            Button(LocalizedStringResource("Previous page", bundle: .module), systemImage: axis.paging.previous) { turn(by: -1) }.disabled(target(by: -1) == nil).help(
                Text("Previous page", bundle: .module))
            Spacer(minLength: 0)
            Button(LocalizedStringResource("Next page", bundle: .module), systemImage: axis.paging.next) { turn(by: 1) }.disabled(target(by: 1) == nil).help(Text("Next page", bundle: .module))
        }.labelStyle(.iconOnly).buttonStyle(.bordered).padding(theme.spacing.sm).opacity(isVisible ? 1 : 0).allowsHitTesting(isVisible).motionAnimation(.snappy, value: isVisible)
    }

    // --- [PAGING]

    private func advance(from current: Item.ID?) -> Advance? {
        let isHeld = !isPlaying || isHovered || isFocused || isScrolling || isSpoken || !playsMotion || renderActivity.isPaused || !motionPolicy.permitsMotion
        return isEnabled && !isHeld && items.count > 1 ? current.flatMap { current in interval.map { Advance(from: current, interval: $0) } } : nil
    }

    private func target(by offset: Int, wrapping: Bool = false) -> Item.ID? {
        let ids = items.map(\.id)
        let current = selection.wrappedValue ?? ids.first
        return RovingFocus.step(in: ids, current: current, offset: offset, boundary: wrapping ? .wrap : boundary).flatMap { $0 == current ? nil : $0 }
    }

    private func turn(by offset: Int, wrapping: Bool = false) { select(target(by: offset, wrapping: wrapping)) }

    private func select(_ id: Item.ID?) { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { selection.wrappedValue = id ?? selection.wrappedValue } }

    private func move(_ delta: RovingDelta) -> Bool {
        let next: Item.ID? =
            switch delta {
            case .left, .up: target(by: -1)
            case .right, .down: target(by: 1)
            case .home: items.first?.id
            case .end: items.last?.id
            case .pageUp, .pageDown: nil
            }
        select(next)
        return next != nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Axis {
    fileprivate var paging: (axes: Axis.Set, cross: Axis, margins: Edge.Set, previous: String, next: String) {
        switch self {
        case .horizontal: (.horizontal, .vertical, .horizontal, "chevron.backward", "chevron.forward")
        case .vertical: (.vertical, .horizontal, .vertical, "chevron.up", "chevron.down")
        }
    }
}
