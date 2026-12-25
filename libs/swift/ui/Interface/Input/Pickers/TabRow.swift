internal import Algorithms
public import Color
public import CoreFoundation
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
    @Namespace private var track
    @FocusState private var focused: Item.ID?

    fileprivate init(
        _ title: LocalizedStringResource, _ items: [Item], selection: OptionSelection<Item.ID>, position: PagePosition? = nil, option: @escaping (Item) -> PickerOption<Content>,
        mark: @escaping (Item) -> Mark
    ) { (self.title, self.items, self.selection, self.position, self.option, drawMark) = (title, items, selection, position, option, mark) }

    public func tabMark<Drawing: View>(@ContentBuilder _ mark: @escaping (Item) -> Drawing) -> TabRow<Item, Content, Drawing> {
        TabRow<Item, Content, Drawing>(title, items, selection: selection, position: position, option: option, mark: mark)
    }

    public func following(_ position: PagePosition?) -> Self { Self(title, items, selection: selection, position: position, option: option, mark: drawMark) }

    private var inset: CGFloat { style.inset ?? theme.spacing.xxs }

    private var height: CGFloat { style.height ?? metrics.minimumDimension }

    private var glyphSize: CGFloat { style.glyphSize ?? theme.typography.font(for: style.font).resolve(in: fontContext).pointSize + theme.spacing.xxs }

    private var eligible: [Item.ID] { items.filter(canActivate).map(\.id) }

    private func canActivate(_ item: Item) -> Bool { option(item).isOffered && selection.canSelect(item.id) }

    private func isEngaged(_ id: Item.ID) -> Bool { selection.ids.contains(id) || [hovered, previewed, focused].contains(id) }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            row.labelStyle(.iconOnly)
        }.theme { [glyphSize] theme in theme.glyphSize = glyphSize }.onRovingMoveCommand(axes: .horizontal, perform: move).defaultFocus($focused, eligible.first(where: selection.ids.contains))
            .onChange(of: eligible) { previous, current in focused = RovingFocus.reconcile(in: current, current: focused, previousOrder: previous) }.onChange(of: items.map(\.id)) { _, ids in
                frames = frames.filter { entry in ids.contains(entry.key) }
            }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).accessibilityAddTraits(selection.allowsSeveral ? [] : .isTabBar)
    }

    private var row: some View {
        let layout = sizing == .fitted ? AnyLayout(HStackLayout(spacing: theme.spacing.xxs)) : AnyLayout(EqualWidthLayout())
        let shape = RoundedRectangle(cornerRadius: theme.radii.control + inset)
        let divided = Set(items.map(\.id).adjacentPairs().lazy.filter { leading, trailing in !isEngaged(leading) && !isEngaged(trailing) }.map(\.1))
        return layout { ForEach(items) { item in tab(item, isDivided: divided.contains(item.id)) } }.motionAnimation(.snappy, value: selection.ids, fallback: .cut).geometryGroup().padding(inset)
            .coordinateSpace(.named(track)).background { position.map { position in PageMark(position: position, frames: items.compactMap { frames[$0.id] }, fill: style.fill[.selected]) } }
            .background(style.track, in: shape).containerShape(shape).pointerDrag(
                Drag.Configuration(axisLock: .horizontal), coordinateSpace: .named(track), isEnabled: !eligible.isEmpty && !selection.allowsSeveral, onTransition: slide)
    }

    private func tab(_ item: Item, isDivided: Bool) -> some View {
        let (space, option) = (track, option(item))
        let title = Text(verbatim: option.text.title)
        let (mark, traits): (ControlState, AccessibilityTraits) = selection.ids.contains(item.id) ? (.selected, .isSelected) : ([], [])
        let isAvailable = canActivate(item)
        let state: ControlState = [mark, hovered == item.id || previewed == item.id ? .hovered : [], focused == item.id ? .focused : [], isAvailable ? [] : .disabled]
        let selected = state.contains(.selected)
        return Button {
            switch option.explain {
            case let explain?: explain()
            case nil: selection.toggle(item.id)
            }
        } label: {
            option.view.accessibilityHidden(true).font(theme.typography.font(for: style.font)).lineLimit(1).foregroundStyle(theme.colors[style.ink[state]]).padding(
                .horizontal, style.labelPadding ?? theme.spacing.sm
            ).frame(maxWidth: sizing == .fitted ? nil : .infinity, minHeight: max(0, height - 2 * inset)).overlay(alignment: .bottom) { selected ? nil : drawMark(item) }.background {
                (selected && position == nil ? style.fill[state] : nil).map { fill in ConcentricRectangle().fill(fill).matchedGeometryEffect(id: selection.allowsSeveral ? item.id : nil, in: space) }
            }
        }.buttonStyle(TabButtonStyle(fill: style.fill, state: state)).focused($focused, equals: item.id).focusEffectDisabled().focusVisibleRing(
            isFocused: focused == item.id, in: ConcentricRectangle()
        ).disabled(!isAvailable && !option.isLocked).accessibilityValue(Text(.unavailable), isEnabled: option.isLocked).overlay(alignment: .leading) {
            Rectangle().fill(style.separator).frame(width: hairline, height: height * style.separatorHeightScale).opacity(isDivided ? 1 : 0).accessibilityHidden(true)
        }.onHoverIntent(item.id, tracking: $hovered).help(title).accessibilityLabel { existing in
            title
            existing
        }.accessibilityAddTraits(traits).onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(space))
        } action: { frame in
            frames[item.id] = frame
        }
    }

    private func slide(_ transition: Drag.Transition) {
        let target = transition.sample.flatMap { sample in
            eligible.contains { frames[$0]?.contains(sample.startLocation) == true } ? eligible.first { frames[$0]?.contains(sample.location) == true } : nil
        }
        switch transition.phase {
        case .active: previewed = target
        case .ended:
            previewed = nil
            choose(target)
        case .cancelled: previewed = nil
        case .idle, .pending: break
        }
    }

    private func move(_ delta: RovingDelta) -> Bool {
        let next: Item.ID? =
            switch delta {
            case .left: RovingFocus.step(in: eligible, current: focused, offset: -1)
            case .right: RovingFocus.step(in: eligible, current: focused, offset: 1)
            case .home: eligible.first
            case .end: eligible.last
            default: nil
            }
        focused = next ?? focused
        selection.choose(selection.isRequired ? next : nil)
        return next != nil
    }

    private func choose(_ id: Item.ID?) {
        focused = id ?? focused
        selection.choose(id)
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

private struct PageMark: View {
    let position: PagePosition
    let frames: [CGRect]
    let fill: AnyShapeStyle?

    var body: some View {
        fill.flatMap { fill in position.frame(among: frames).map { (fill, $0) } }.map { fill, frame in
            ConcentricRectangle().fill(fill).frame(width: frame.width, height: frame.height).position(x: frame.midX, y: frame.midY)
        }.environment(\.layoutDirection, .leftToRight).allowsHitTesting(false).accessibilityHidden(true)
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
        zip(subviews, subviews.indices).forEach { subview, index in
            subview.place(at: CGPoint(x: bounds.minX + CGFloat(index) * share, y: bounds.minY), proposal: ProposedViewSize(width: share, height: bounds.height))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PagePosition {
    func frame(among frames: [CGRect]) -> CGRect? {
        let place = min(max(value, 0), Double(max(frames.count - 1, 0)))
        return Int(exactly: place.rounded(.down)).flatMap { frames.indices.contains($0) ? $0 : nil }.map { page in
            let (from, to, part) = (frames[page], frames[min(page + 1, frames.count - 1)], CGFloat(place) - CGFloat(page))
            return CGRect(
                x: from.minX + (to.minX - from.minX) * part, y: from.minY + (to.minY - from.minY) * part, width: from.width + (to.width - from.width) * part,
                height: from.height + (to.height - from.height) * part)
        }
    }
}

extension EnvironmentValues { @Entry public var tabRowStyle: TabRowStyle = .standard }

extension View { public func tabRowStyle(_ style: TabRowStyle) -> some View { environment(\.tabRowStyle, style) } }
