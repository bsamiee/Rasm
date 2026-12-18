internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum TabDistribution: Hashable, Sendable {
    case equal
    case fitted
}

// --- [MODELS] --------------------------------------------------------------------------

public struct TabRowStyle: Sendable {
    public static let standard = Self()

    public var distribution: TabDistribution
    public var font: Typography.Role
    public var glyphSize: CGFloat?
    public var height: CGFloat?
    public var inset: CGFloat?
    public var labelPadding: CGFloat?
    public var separatorHeightScale: CGFloat
    public var track: AnyShapeStyle
    public var selected: AnyShapeStyle
    public var hovered: AnyShapeStyle
    public var pressed: AnyShapeStyle
    public var separator: AnyShapeStyle

    public init(
        distribution: TabDistribution = .equal, font: Typography.Role = .callout, glyphSize: CGFloat? = nil, height: CGFloat? = nil, inset: CGFloat? = nil, labelPadding: CGFloat? = nil,
        separatorHeightScale: CGFloat = 0.5, track: some ShapeStyle = .fill.quinary, selected: some ShapeStyle = .fill.secondary, hovered: some ShapeStyle = .fill.quaternary,
        pressed: some ShapeStyle = .fill.tertiary, separator: some ShapeStyle = .separator
    ) {
        self.distribution = distribution
        self.font = font
        self.glyphSize = glyphSize
        self.height = height
        self.inset = inset
        self.labelPadding = labelPadding
        self.separatorHeightScale = separatorHeightScale
        self.track = AnyShapeStyle(track)
        self.selected = AnyShapeStyle(selected)
        self.hovered = AnyShapeStyle(hovered)
        self.pressed = AnyShapeStyle(pressed)
        self.separator = AnyShapeStyle(separator)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var tabRowStyle: TabRowStyle = .standard }

extension View { public func tabRowStyle(_ style: TabRowStyle) -> some View { environment(\.tabRowStyle, style) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct TabRow<ID: Hashable & Sendable, TabLabel: View, Mark: View>: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    private let items: [OptionItem<ID>]
    private let selection: OptionSelection<ID>
    private let label: (OptionItem<ID>) -> TabLabel
    private let mark: (OptionItem<ID>) -> Mark

    @Environment(\.theme) private var theme
    @Environment(\.tabRowStyle) private var style
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.fontResolutionContext) private var fontContext
    @State private var frames: [ID: CGRect] = [:]
    @State private var hovered: ID?
    @State private var previewed: ID?
    @Namespace private var track
    @FocusState private var focused: ID?

    public init(
        _ title: LocalizedStringResource, items: [OptionItem<ID>], selection: OptionSelection<ID>, @ContentBuilder label: @escaping (OptionItem<ID>) -> TabLabel,
        @ContentBuilder mark: @escaping (OptionItem<ID>) -> Mark
    ) {
        self.title = title
        self.items = items
        self.selection = selection
        self.label = label
        self.mark = mark
    }

    private var inset: CGFloat { style.inset ?? theme.spacing.xxs }

    private var height: CGFloat { style.height ?? metrics.minimumDimension }

    private var glyphSize: CGFloat { style.glyphSize ?? theme.typography.font(for: style.font).resolve(in: fontContext).pointSize + theme.spacing.xxs }

    private var eligible: [ID] { items.filter(canActivate).map(\.id) }

    private func canActivate(_ item: OptionItem<ID>) -> Bool { !item.isDisabled && selection.canSelect(item.id) }

    private func isEngaged(_ id: ID) -> Bool { selection.isSelected(id) || [hovered, previewed, focused].contains(id) }

    // --- [BODY]

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            items.allSatisfy { $0.icon != nil } ? row.labelStyle(.iconOnly) : nil
        }.environment(\.glyphMetrics, GlyphMetrics(defaultSize: glyphSize)).onRovingMoveCommand(axes: .horizontal, perform: move).defaultFocus($focused, eligible.first(where: selection.isSelected))
            .onChange(of: eligible) { previous, current in
                switch focused {
                case let active? where !current.contains(active): focused = RovingFocus.reconcile(in: current, current: active, previousOrder: previous)
                default: break
                }
            }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).accessibilityAddTraits(selection.allowsMultiple ? [] : .isTabBar)
    }

    private var row: some View {
        let layout = style.distribution == .equal ? AnyLayout(EqualWidthLayout()) : AnyLayout(HStackLayout(spacing: theme.spacing.xxs))
        let shape = RoundedRectangle(cornerRadius: theme.radii.control + inset)
        let divided = Set(items.map(\.id).adjacentPairs().lazy.filter { leading, trailing in !isEngaged(leading) && !isEngaged(trailing) }.map(\.1))
        return layout { ForEach(items) { item in tab(item, isDivided: divided.contains(item.id)) } }.motionAnimation(.snappy, value: selection.selectedIDs, fallback: .cut).geometryGroup().padding(
            inset
        ).coordinateSpace(.named(track)).background(style.track, in: shape).containerShape(shape).pointerDrag(
            Drag.Configuration(axisLock: .horizontal), coordinateSpace: .named(track), isEnabled: !eligible.isEmpty && !selection.allowsMultiple, onTransition: slide)
    }

    private func tab(_ item: OptionItem<ID>, isDivided: Bool) -> some View {
        let space = track
        let selected = selection.isSelected(item.id)
        let available = canActivate(item)
        let ink: Palette.Role = !available ? .disabled : isEngaged(item.id) ? .primary : .secondary
        let hairline = hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast)
        return Button {
            selection.toggle(item.id)
        } label: {
            label(item).accessibilityHidden(true).font(theme.typography.font(for: style.font)).lineLimit(1).foregroundStyle(theme.colors[ink]).padding(
                .horizontal, style.labelPadding ?? theme.spacing.sm
            ).frame(maxWidth: style.distribution == .equal ? .infinity : nil, minHeight: max(0, height - 2 * inset)).overlay(alignment: .bottom) { selected ? nil : mark(item) }.background {
                selected ? ConcentricRectangle().fill(style.selected).matchedGeometryEffect(id: selection.allowsMultiple ? item.id : nil, in: space) : nil
            }
        }.buttonStyle(TabButtonStyle(rest: hovered == item.id || previewed == item.id ? style.hovered : nil, pressed: style.pressed, isSelected: selected)).focused($focused, equals: item.id)
            .focusEffectDisabled().focusVisibleRing(isFocused: focused == item.id, in: ConcentricRectangle()).disabled(!available).overlay(alignment: .leading) {
                Rectangle().fill(style.separator).frame(width: hairline, height: height * style.separatorHeightScale).opacity(isDivided ? 1 : 0).accessibilityHidden(true)
            }.onHoverIntent { inside in hovered = inside ? item.id : hovered == item.id ? nil : hovered }.help(Text(item.title)).accessibilityLabel { existing in
                Text(item.title)
                existing
            }.accessibilityAddTraits(selected ? .isSelected : []).onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(space))
            } action: { frame in
                frames[item.id] = frame
            }.onDisappear { frames[item.id] = nil }
    }

    // --- [INPUT]

    private func slide(_ transition: Drag.Transition) {
        let target = transition.sample.flatMap { sample in
            eligible.contains { frames[$0]?.contains(sample.startLocation) == true } ? eligible.first { frames[$0]?.contains(sample.location) == true } : nil
        }
        switch transition.phase {
        case .active: previewed = target
        case .ended:
            previewed = nil
            target.map(choose)
        case .cancelled: previewed = nil
        case .idle, .pending: break
        }
    }

    private func move(_ delta: RovingDelta) -> Bool {
        let next: ID? =
            switch delta {
            case .left: RovingFocus.step(in: eligible, current: focused, offset: -1)
            case .right: RovingFocus.step(in: eligible, current: focused, offset: 1)
            case .home: eligible.first
            case .end: eligible.last
            default: nil
            }
        return next.map { id in
            switch selection {
            case .single: choose(id)
            case .optional, .multiple: focused = id
            }
            return true
        } ?? false
    }

    private func choose(_ id: ID) {
        focused = id
        selection.toggle(id)
    }
}

extension TabRow where TabLabel == Label<Text, Glyph?> {
    public init(_ title: LocalizedStringResource, items: [OptionItem<ID>], selection: OptionSelection<ID>, @ContentBuilder mark: @escaping (OptionItem<ID>) -> Mark) {
        self.init(title, items: items, selection: selection, label: { $0.label }, mark: mark)
    }
}

extension TabRow where TabLabel == Label<Text, Glyph?>, Mark == EmptyView {
    public init(_ title: LocalizedStringResource, items: [OptionItem<ID>], selection: OptionSelection<ID>) { self.init(title, items: items, selection: selection) { _ in EmptyView() } }
}

private struct TabButtonStyle: ButtonStyle {
    let rest: AnyShapeStyle?
    let pressed: AnyShapeStyle
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background { (isSelected ? nil : configuration.isPressed ? pressed : rest).map { fill in ConcentricRectangle().fill(fill) } }.contentShape(Rectangle())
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
