public import Color
public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DividedStack<Content: View>: View {
    private let axis: Axis
    private let alignment: Alignment
    private let spacing: CGFloat?
    private let insets: EdgeInsets
    private let dividerInsets: EdgeInsets?
    private let dividerColor: SolvedColorScheme.Role
    private let content: Content

    @Environment(\.theme.spacing.item) private var itemSpacing
    @Environment(\.hairlineWidth) private var hairline

    public init(
        axis: Axis = .vertical, alignment: Alignment = .leading, spacing: CGFloat? = nil, insets: EdgeInsets = EdgeInsets(),
        dividerInsets: EdgeInsets? = nil, dividerColor: SolvedColorScheme.Role = .borderSubtle, @ContentBuilder content: () -> Content
    ) {
        self.axis = axis
        self.alignment = alignment
        self.spacing = spacing
        self.insets = insets
        self.dividerInsets = dividerInsets
        self.dividerColor = dividerColor
        self.content = content()
    }

    public var body: some View {
        let gap = spacing ?? itemSpacing
        let first: Edge = axis == .horizontal ? .leading : .top
        let (width, height) = axis.oriented(hairline, CGFloat?.none)
        let divider = Rectangle().fill(dividerColor).frame(width: width, height: height).padding(dividerInsets ?? insets.replacing([first: 0, first.opposite: 0])).accessibilityHidden(true)

        Group(subviews: content) { subviews in
            AnyLayout(along: axis, alignment: alignment, spacing: 0) {
                ForEach(subviews) { subview in
                    let isLast = subview.id == subviews.last?.id
                    let toLines: [Edge: CGFloat] = [first: subview.id == subviews.first?.id ? nil : gap, first.opposite: isLast ? nil : gap].compactMapValues(\.self)
                    subview.padding(insets.replacing(toLines).replacing(subview.containerValues.rowInsets))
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

    fileprivate subscript(rowInset edges: Edge.Set.RawValue) -> CGFloat? {
        get { Edge.allCases.first { Edge.Set(rawValue: edges).contains(Edge.Set($0)) }.flatMap { rowInsets[$0] } }
        set { Edge.allCases.filter { Edge.Set(rawValue: edges).contains(Edge.Set($0)) }.forEach { rowInsets[$0] = newValue } }
    }
}

extension EdgeInsets {
    func replacing(_ lengths: [Edge: CGFloat]) -> Self {
        Self(top: lengths[.top] ?? top, leading: lengths[.leading] ?? leading, bottom: lengths[.bottom] ?? bottom, trailing: lengths[.trailing] ?? trailing)
    }
}

extension View { public func rowInsets(_ edges: Edge.Set = .all, _ length: CGFloat?) -> some View { containerValue(\.[rowInset: edges.rawValue], length) } }
