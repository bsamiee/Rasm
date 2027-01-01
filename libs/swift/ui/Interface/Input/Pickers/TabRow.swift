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

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct TabRowStyle: Sendable {
    public var font: Typography.Role = .callout
    public var glyphSize: CGFloat?
    public var height: CGFloat?
    public var corners: CornerRadii.Tier = .control
    public var inset: CGFloat?
    public var labelPadding: CGFloat?
    public var spacing: CGFloat?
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
    @State private var compact: [Item.ID: CGRect] = [:]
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

    public var body: some View {
        let choices = OrderedDictionary(items.lazy.map { item in (item.id, (item: item, option: option(item))) }) { first, next in
            first.option.isDisabled && !next.option.isDisabled || first.option.isLocked && next.option.isOffered ? next : first
        }
        let tabs = choices.values.elements
        let canSelect = selection.canSelect
        let available = OrderedSet(uncheckedUniqueElements: tabs.compactMap { item, option in option.isOffered && canSelect(item.id) ? item.id : nil })
        let selected = selection.ids
        let engaged = selected.union([hovered, previewed, focused].compacted())
        let divided = Set(choices.keys.lazy.adjacentPairs().filter { leading, trailing in !engaged.contains(leading) && !engaged.contains(trailing) }.map(\.1))
        ViewThatFits(in: .horizontal) {
            row(tabs, offering: available, selected: selected, divided: divided, frames: $frames)
            row(tabs, offering: available, selected: selected, divided: divided, frames: $compact).labelStyle(.iconOnly)
        }.theme { [glyphSize] theme in theme.glyphSize = glyphSize }.onRovingMoveCommand(axes: .horizontal) { delta in move(delta, among: available) }.defaultFocus(
            $focused, available.first(where: selected.contains)
        ).onChange(of: available) { previous, current in
            focused = RovingFocus.reconcile(in: current.elements, current: focused, previousOrder: previous.elements)
            sliding.origin = sliding.origin.flatMap { current.contains($0) ? $0 : nil }
            previewed = nil
        }.onChange(of: choices.keys) { _, ids in
            frames = frames.filter { entry in ids.contains(entry.key) }
            compact = compact.filter { entry in ids.contains(entry.key) }
        }.onDisappear { (previewed, sliding) = (nil, (nil, nil)) }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).accessibilityAddTraits(
            selection.allowsSeveral ? [] : .isTabBar)
    }

    public func tabMark<Drawing: View>(@ContentBuilder _ mark: @escaping (Item) -> Drawing) -> TabRow<Item, Content, Drawing> {
        TabRow<Item, Content, Drawing>(title, items, selection: selection, position: position, option: option, mark: mark)
    }

    public func following(_ position: PagePosition?) -> Self {
        var row = self
        row.position = position
        return row
    }

    private func row(
        _ tabs: [(item: Item, option: PickerOption<Content>)], offering available: OrderedSet<Item.ID>, selected: Set<Item.ID>, divided: Set<Item.ID>, frames: Binding<[Item.ID: CGRect]>
    ) -> some View {
        let layout = sizing == .fitted ? AnyLayout(HStackLayout(spacing: style.spacing ?? theme.spacing.xxs)) : AnyLayout(EqualWidthLayout())
        let shape = RoundedRectangle(cornerRadius: theme.radii[style.corners])
        let followed = position?.frame(among: tabs.map { item, _ in frames.wrappedValue[item.id] })
        func tabID(at point: CGPoint) -> Item.ID? { available.first { id in frames.wrappedValue[id]?.contains(point) == true } }
        return layout {
            ForEach(tabs, id: \.item.id) { item, option in
                let state: ControlState = [
                    selected.contains(item.id) ? .selected : [], hovered == item.id || previewed == item.id ? .hovered : [], focused == item.id ? .focused : [],
                    available.contains(item.id) ? [] : .disabled
                ]
                tab(item, option: option, frames: frames, state: state, isDivided: divided.contains(item.id), isFollowed: followed != nil)
            }
        }.motionAnimation(.snappy, value: selected, fallback: .cut).geometryGroup().padding(inset).coordinateSpace(.named(track)).background {
            switch (style.fill[.selected], followed) {
            case (let fill?, let followed?):
                ConcentricRectangle().fill(fill).frame(width: followed.width, height: followed.height).position(x: followed.midX, y: followed.midY).environment(\.layoutDirection, .leftToRight)
                    .allowsHitTesting(false).accessibilityHidden(true)
            default: EmptyView()
            }
        }.background(style.track, in: shape).containerShape(shape).pointerDrag(
            Drag.Configuration(axisLock: .horizontal), coordinateSpace: .named(track), isEnabled: !available.isEmpty && !selection.allowsSeveral,
            shouldBegin: { contact in
                let origin = tabID(at: contact.start)
                sliding = (origin, nil)
                return origin != nil
            }, onTransition: { transition in slide(transition, among: available, tab: tabID) })
    }

    private func tab(_ item: Item, option: PickerOption<Content>, frames: Binding<[Item.ID: CGRect]>, state: ControlState, isDivided: Bool, isFollowed: Bool) -> some View {
        let space = track
        let title = Text(verbatim: option.text.title)
        let selected = state.contains(.selected)
        return Button {
            let isSlide = sliding.origin != nil || sliding.end != nil && sliding.end == NSApp.currentEvent?.timestamp
            (isSlide ? nil : option)?.activate { selection.toggle(item.id) }
        } label: {
            option.view.accessibilityHidden(true).font(theme.typography.font(for: style.font)).lineLimit(1).foregroundStyle(theme.colors[style.ink[state]]).padding(
                .horizontal, style.labelPadding ?? theme.spacing.sm
            ).frame(maxWidth: sizing == .fitted ? nil : .infinity, minHeight: max(0, height - 2 * inset)).overlay(alignment: .bottom) { selected ? nil : drawMark(item) }.background {
                (selected && !isFollowed ? style.fill[state] : nil).map { fill in ConcentricRectangle().fill(fill).matchedGeometryEffect(id: selection.allowsSeveral ? item.id : nil, in: space) }
            }
        }.buttonStyle(TabButtonStyle(fill: style.fill, state: state)).focused($focused, equals: item.id).focusEffectDisabled().focusVisibleRing(
            isFocused: focused == item.id, in: ConcentricRectangle()
        ).disabled(state.contains(.disabled) && !option.isLocked).accessibilityValue(Text(.unavailable), isEnabled: option.isLocked).overlay(alignment: .leading) {
            Rectangle().fill(style.separator).frame(width: hairline, height: height * style.separatorHeightScale).opacity(isDivided ? 1 : 0).accessibilityHidden(true)
        }.onHoverIntent(item.id, tracking: $hovered).help(title).accessibilityLabel { existing in
            title
            existing
        }.accessibilityAddTraits(selected ? .isSelected : []).onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(space))
        } action: { frame in
            frames.wrappedValue[item.id] = frame
        }
    }

    private func slide(_ transition: Drag.Transition, among available: OrderedSet<Item.ID>, tab: (CGPoint) -> Item.ID?) {
        let target = sliding.origin.map(available.contains) == true ? transition.sample.flatMap { sample in tab(sample.location) } : nil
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

    private func move(_ delta: RovingDelta, among eligible: OrderedSet<Item.ID>) -> Bool {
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

extension EnvironmentValues { @Entry public var tabRowStyle = TabRowStyle() }

extension View { public func tabRowStyle(_ style: TabRowStyle) -> some View { environment(\.tabRowStyle, style) } }
