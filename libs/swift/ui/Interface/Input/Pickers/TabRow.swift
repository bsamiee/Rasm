internal import Algorithms
internal import AppKit
public import Color
public import CoreFoundation
private import Desktop
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TabRowStyle: Sendable {
    public static let standard = Self()

    public var font: Typography.Role = .callout
    public var glyphSize: CGFloat? = nil
    public var height: CGFloat? = nil
    public var inset: CGFloat? = nil
    public var labelPadding: CGFloat? = nil
    public var separatorHeightScale: CGFloat = 0.5
    public var track: AnyShapeStyle = AnyShapeStyle(.fill.quinary)
    public var separator: AnyShapeStyle = AnyShapeStyle(.separator)
    public var fill: StateValue<AnyShapeStyle?> = StateValue(nil, [.hovered: AnyShapeStyle(.fill.quaternary), .pressed: AnyShapeStyle(.fill.tertiary), .selected: AnyShapeStyle(.fill.secondary)])
    public var ink: StateValue<SolvedColorScheme.Role> = StateValue(.secondary, [.hovered: .primary, .focused: .primary, .selected: .primary, .disabled: .disabled])
}

public struct TabRow<Item: Identifiable, Content: View, Mark: View>: View where Item.ID: Sendable {
    private let title: LocalizedStringResource
    private let items: [Item]
    private let selection: OptionSelection<Item.ID>
    private let option: (Item) -> PickerOption<Content>
    private let drawMark: (Item) -> Mark
    private var position: PagePosition?

    @Environment(\.theme) private var theme
    @Environment(\.tabRowStyle) private var style
    @Environment(\.buttonSizing) private var sizing
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.fontResolutionContext) private var fontContext

    @State private var frames: [Item.ID: CGRect] = [:]
    @State private var hovered: Item.ID?
    @State private var previewed: Item.ID?
    @State private var sliding: (origin: Item.ID?, end: TimeInterval?) = (nil, nil)

    @Namespace private var track

    @FocusState private var focused: Item.ID?

    fileprivate init(
        _ title: LocalizedStringResource, _ items: [Item], selection: OptionSelection<Item.ID>, position: PagePosition? = nil, option: @escaping (Item) -> PickerOption<Content>,
        mark: @escaping (Item) -> Mark
    ) { (self.title, self.items, self.selection, self.position, self.option, drawMark) = (title, items, selection, position, option, mark) }

    private var inset: CGFloat { style.inset ?? theme.spacing.xxs }
    private var height: CGFloat { style.height ?? metrics.minimumDimension }
    private var glyphSize: CGFloat { style.glyphSize ?? theme.typography.font(for: style.font).resolve(in: fontContext).pointSize + theme.spacing.xxs }
    private var eligible: [Item.ID] { items.compactMap { item in option(item).isOffered && selection.canSelect(item.id) ? item.id : nil } }

    public var body: some View {
        let available = eligible
        let strip = row(offering: Set(available))
        ViewThatFits(in: .horizontal) {
            strip
            strip.labelStyle(.iconOnly)
        }.theme { [glyphSize] theme in theme.glyphSize = glyphSize }.onRovingMoveCommand(axes: .horizontal, perform: move).defaultFocus($focused, available.first(where: selection.ids.contains))
            .onChange(of: available) { previous, current in
                focused = RovingFocus.reconcile(in: current, current: focused, previousOrder: previous)
                previewed = previewed.flatMap { id in current.contains(id) ? id : nil }
            }.onChange(of: Set(items.lazy.map(\.id))) { _, ids in frames = frames.filter { entry in ids.contains(entry.key) } }.onDisappear { (previewed, sliding) = (nil, (nil, nil)) }
            .accessibilityElement(children: .contain).accessibilityLabel(Text(title)).accessibilityAddTraits(selection.allowsSeveral ? [] : .isTabBar)
    }

    public func tabMark<Drawing: View>(@ContentBuilder _ mark: @escaping (Item) -> Drawing) -> TabRow<Item, Content, Drawing> {
        TabRow<Item, Content, Drawing>(title, items, selection: selection, position: position, option: option, mark: mark)
    }

    public func following(_ position: PagePosition?) -> Self { Self(title, items, selection: selection, position: position, option: option, mark: drawMark) }

    private func row(offering available: Set<Item.ID>) -> some View {
        let layout = sizing == .fitted ? AnyLayout(HStackLayout(spacing: theme.spacing.xxs)) : AnyLayout(EqualWidthLayout())
        let shape = RoundedRectangle(cornerRadius: theme.radii.control + inset)
        let engaged = selection.ids.union([hovered, previewed, focused].compacted())
        let divided = Set(items.lazy.map(\.id).adjacentPairs().filter { leading, trailing in !engaged.contains(leading) && !engaged.contains(trailing) }.map(\.1))
        let followed = position?.frame(among: items.map { item in frames[item.id] })
        return layout { ForEach(items) { item in tab(item, isAvailable: available.contains(item.id), isDivided: divided.contains(item.id), isFollowed: followed != nil) } }.motionAnimation(
            .snappy, value: selection.ids, fallback: .cut
        ).geometryGroup().padding(inset).coordinateSpace(.named(track)).background {
            if let fill = style.fill[.selected], let followed {
                ConcentricRectangle().fill(fill).frame(width: followed.width, height: followed.height).position(x: followed.midX, y: followed.midY).environment(\.layoutDirection, .leftToRight)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }.background(style.track, in: shape).containerShape(shape).pointerDrag(
            Drag.Configuration(axisLock: .horizontal), coordinateSpace: .named(track), isEnabled: !available.isEmpty && !selection.allowsSeveral,
            shouldBegin: { contact in
                sliding.origin = tab(at: contact.start)
                return sliding.origin != nil
            }, onTransition: slide)
    }

    private func tab(_ item: Item, isAvailable: Bool, isDivided: Bool, isFollowed: Bool) -> some View {
        let (space, option) = (track, option(item))
        let title = Text(verbatim: option.text.title)
        let selected = selection.ids.contains(item.id)
        let state: ControlState = [selected ? .selected : [], hovered == item.id || previewed == item.id ? .hovered : [], focused == item.id ? .focused : [], isAvailable ? [] : .disabled]
        return Button {
            let isSlide = sliding.origin != nil || sliding.end != nil && sliding.end == NSApp.currentEvent?.timestamp
            option.activate { selection.toggle(isSlide ? nil : item.id) }
        } label: {
            option.view.accessibilityHidden(true).font(theme.typography.font(for: style.font)).lineLimit(1).foregroundStyle(theme.colors[style.ink[state]]).padding(
                .horizontal, style.labelPadding ?? theme.spacing.sm
            ).frame(maxWidth: sizing == .fitted ? nil : .infinity, minHeight: max(0, height - 2 * inset)).overlay(alignment: .bottom) { selected ? nil : drawMark(item) }.background {
                (selected && !isFollowed ? style.fill[state] : nil).map { fill in ConcentricRectangle().fill(fill).matchedGeometryEffect(id: selection.allowsSeveral ? item.id : nil, in: space) }
            }
        }.buttonStyle(TabButtonStyle(fill: style.fill, state: state)).focused($focused, equals: item.id).focusEffectDisabled().focusVisibleRing(
            isFocused: focused == item.id, in: ConcentricRectangle()
        ).disabled(!isAvailable && !option.isLocked).accessibilityValue(Text(.unavailable), isEnabled: option.isLocked).overlay(alignment: .leading) {
            Rectangle().fill(style.separator).frame(width: hairline, height: height * style.separatorHeightScale).opacity(isDivided ? 1 : 0).accessibilityHidden(true)
        }.onHoverIntent(item.id, tracking: $hovered).help(title).accessibilityLabel { existing in
            title
            existing
        }.accessibilityAddTraits(selected ? .isSelected : []).onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(space))
        } action: { frame in
            frames[item.id] = frame
        }
    }

    private func tab(at point: CGPoint) -> Item.ID? { eligible.first { frames[$0]?.contains(point) == true } }

    private func slide(_ transition: Drag.Transition) {
        let isOffered = sliding.origin.map(eligible.contains) == true
        let target = isOffered ? transition.sample.flatMap { sample in tab(at: sample.location) } : nil
        switch transition.phase {
        case .active: previewed = target
        case .ended:
            (previewed, sliding) = (nil, (nil, transition.sample?.timestamp))
            selection.choose(target)
            focused = target.flatMap { id in selection.ids.contains(id) ? id : nil } ?? focused
        case .cancelled: (previewed, sliding) = (nil, (nil, nil))
        case .idle, .pending: break
        }
    }

    private func move(_ delta: RovingDelta) -> Bool {
        let next = RovingFocus.step(in: eligible, current: focused, delta: delta, along: .horizontal)
        focused = next ?? focused
        selection.choose(selection.isRequired ? next : nil)
        return next != nil
    }
}

extension TabRow where Mark == EmptyView {
    public init(_ title: LocalizedStringResource, _ items: [Item], selection: Binding<Item.ID>, option: @escaping (Item) -> PickerOption<Content>) {
        self.init(title, items, selection: OptionSelection(selection), option: option) { _ in EmptyView() }
    }

    public init(_ title: LocalizedStringResource, _ items: [Item], selection: Binding<Item.ID?>, option: @escaping (Item) -> PickerOption<Content>) {
        self.init(title, items, selection: OptionSelection(selection), option: option) { _ in EmptyView() }
    }

    public init(_ title: LocalizedStringResource, _ items: [Item], selection: Binding<Set<Item.ID>>, limit: Int? = nil, option: @escaping (Item) -> PickerOption<Content>) {
        self.init(title, items, selection: OptionSelection(selection, limit: limit), option: option) { _ in EmptyView() }
    }
}

private struct TabButtonStyle: ButtonStyle {
    let fill: StateValue<AnyShapeStyle?>
    let state: ControlState

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background { (state.contains(.selected) ? nil : fill[configuration.isPressed ? state.union(.pressed) : state]).map { fill in ConcentricRectangle().fill(fill) } }
            .contentShape(Rectangle())
    }
}

private struct EqualWidthLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let ideal = subviews.lazy.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal * CGFloat(subviews.count)
        let share = ProposedViewSize(width: width / CGFloat(max(1, subviews.count)), height: proposal.height)
        return CGSize(width: width, height: subviews.lazy.map { $0.sizeThatFits(share).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let share = bounds.width / CGFloat(max(1, subviews.count))
        subviews.enumerated().forEach { index, subview in
            subview.place(at: CGPoint(x: bounds.minX + CGFloat(index) * share, y: bounds.minY), proposal: ProposedViewSize(width: share, height: bounds.height))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PagePosition {
    func frame(among frames: [CGRect?]) -> CGRect? {
        let place = min(max(value, 0), Double(max(frames.count - 1, 0)))
        return Int(exactly: place.rounded(.down)).flatMap { page in
            let start = frames.indices.contains(page) ? frames[page] : nil
            let end = place == Double(page) ? start : frames[page + 1]
            return start.flatMap { start in end.map { end in start.interpolated(to: end, at: place - Double(page)) } }
        }
    }
}

extension EnvironmentValues { @Entry public var tabRowStyle: TabRowStyle = .standard }

extension View { public func tabRowStyle(_ style: TabRowStyle) -> some View { environment(\.tabRowStyle, style) } }
