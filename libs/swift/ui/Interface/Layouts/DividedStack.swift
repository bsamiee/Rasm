public import Color
public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public nonisolated struct RowMetrics: Equatable, Sendable, ViewModifier {
    public var insets: EdgeInsets = EdgeInsets()
    public var minimumHeight: CGFloat? = nil
    public var alignment: Alignment = .leading

    @MainActor public func body(content: Content) -> some View {
        content.environment(\.enclosingRow, self).padding(insets).frame(maxWidth: .infinity, minHeight: minimumHeight?.nonnegativeFinite, alignment: alignment).contentShape(.rect).geometryGroup()
    }

    func resolving(_ values: ContainerValues) -> Self {
        let row = values.rowMetrics ?? self
        return Self(insets: row.insets.replacing(values.rowInsets), minimumHeight: row.minimumHeight, alignment: row.alignment)
    }
}

public struct DividedStack<Content: View>: View {
    private let axis: Axis
    private let alignment: Alignment
    private let spacing: CGFloat?
    private let insets: EdgeInsets
    private let dividerInsets: EdgeInsets?
    private let dividerColor: SolvedColorScheme.Role
    private let rows: RowMetrics?
    private let content: Content

    @Environment(\.theme.spacing.item) private var itemSpacing
    @Environment(\.hairlineWidth) private var hairline

    public init(
        axis: Axis = .vertical, alignment: Alignment = .leading, spacing: CGFloat? = nil, insets: EdgeInsets = EdgeInsets(), dividerInsets: EdgeInsets? = nil,
        dividerColor: SolvedColorScheme.Role = .borderSubtle, rows: RowMetrics? = nil, @ContentBuilder content: () -> Content
    ) {
        (self.axis, self.alignment, self.spacing, self.rows) = (axis, alignment, spacing, rows)
        (self.insets, self.dividerInsets, self.dividerColor, self.content) = (insets, dividerInsets, dividerColor, content())
    }

    public var body: some View {
        let gap = spacing ?? itemSpacing
        let padded = { (before: CGFloat?, after: CGFloat?) in
            let (leading, top) = axis.oriented(before, CGFloat?.none)
            let (trailing, bottom) = axis.oriented(after, CGFloat?.none)
            return EdgeInsets(top: top ?? insets.top, leading: leading ?? insets.leading, bottom: bottom ?? insets.bottom, trailing: trailing ?? insets.trailing)
        }
        let (width, height) = axis.oriented(hairline, CGFloat?.none)
        let divider = Rectangle().fill(dividerColor).frame(width: width, height: height).padding(dividerInsets ?? padded(0, 0)).accessibilityHidden(true)

        Group(subviews: content) { subviews in
            AnyLayout(along: axis, alignment: alignment, spacing: 0) {
                ForEach(subviews) { subview in
                    let isLast = subview.id == subviews.last?.id
                    let padding = padded(subview.id == subviews.first?.id ? nil : gap, isLast ? nil : gap)
                    switch rows ?? subview.containerValues.rowMetrics {
                    case let row?: subview.modifier(row.resolving(subview.containerValues)).padding(padding)
                    case nil: subview.padding(padding.replacing(subview.containerValues.rowInsets))
                    }
                    isLast ? nil : divider.zIndex(-1)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AnyLayout {
    init(along axis: Axis, alignment: Alignment = .center, spacing: CGFloat) {
        self = axis == .horizontal ? Self(HStackLayout(alignment: alignment.vertical, spacing: spacing)) : Self(VStackLayout(alignment: alignment.horizontal, spacing: spacing))
    }
}

extension ContainerValues {
    @Entry var rowInsets: [Edge: CGFloat] = [:]
    @Entry fileprivate var rowMetrics: RowMetrics?

    fileprivate subscript(rowInset edges: [Edge]) -> CGFloat? {
        get { edges.first.flatMap { rowInsets[$0] } }
        set { edges.forEach { rowInsets[$0] = newValue } }
    }
}

extension EnvironmentValues { @Entry var enclosingRow: RowMetrics? }

extension EdgeInsets {
    var negated: Self { Self(top: -top, leading: -leading, bottom: -bottom, trailing: -trailing) }

    func replacing(_ lengths: [Edge: CGFloat]) -> Self {
        Self(top: lengths[.top] ?? top, leading: lengths[.leading] ?? leading, bottom: lengths[.bottom] ?? bottom, trailing: lengths[.trailing] ?? trailing)
    }
}

extension View {
    public func rowMetrics(_ metrics: RowMetrics) -> some View { containerValue(\.rowMetrics, metrics) }

    public func rowInsets(_ edges: Edge.Set = .all, _ length: CGFloat?) -> some View {
        let chosen = Edge.allCases.filter { edges.contains(Edge.Set($0)) }
        return containerValue(\.[rowInset: chosen], length)
    }
}
