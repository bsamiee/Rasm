public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct DividedStack<Content: View>: View {
    private let axis: Axis
    private let spacing: CGFloat?
    private let insets: EdgeInsets
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline

    public init(axis: Axis = .vertical, spacing: CGFloat? = nil, insets: EdgeInsets = EdgeInsets(), @ContentBuilder content: () -> Content) {
        self.axis = axis
        self.spacing = spacing
        self.insets = insets
        self.content = content()
    }

    public var body: some View {
        let gap = spacing ?? theme.spacing.item
        let (layout, width, height, ends): (AnyLayout, CGFloat?, CGFloat?, (first: Edge, last: Edge)) =
            switch axis {
            case .vertical: (AnyLayout(VStackLayout(alignment: .leading, spacing: 0)), nil, hairline, (.top, .bottom))
            case .horizontal: (AnyLayout(HStackLayout(spacing: 0)), hairline, nil, (.leading, .trailing))
            }

        Group(subviews: content) { subviews in
            layout {
                ForEach(subviews) { subview in
                    let isLast = subview.id == subviews.last?.id
                    let toLines: [Edge: CGFloat] = [ends.first: subview.id == subviews.first?.id ? nil : gap, ends.last: isLast ? nil : gap].compactMapValues(\.self)
                    subview.padding(insets.replacing(toLines).replacing(subview.containerValues.rowInsets))
                    isLast
                        ? nil
                        : Rectangle().fill(theme.colors.borderSubtle).frame(width: width, height: height).padding(insets.replacing([ends.first: 0, ends.last: 0])).zIndex(-1).accessibilityHidden(true)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
