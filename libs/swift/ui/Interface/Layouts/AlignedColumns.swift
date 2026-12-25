public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum ColumnWidthsKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) { value.merge(nextValue(), uniquingKeysWith: max) }
}

private struct AlignedColumns: ViewModifier {
    @State private var widths: [Int: CGFloat] = [:]

    func body(content: Content) -> some View {
        content.environment(\.columnWidths, widths).onPreferenceChange(ColumnWidthsKey.self) { widths = $0 }.transformPreference(ColumnWidthsKey.self) { $0 = [:] }
    }
}

public enum ColumnWidth: Hashable, Sendable {
    case fitted
    case filling
    case shared(minimum: CGFloat = 0, priority: Double = 0)
}

private struct AlignedColumn: ViewModifier {
    @Environment(\.columnWidths) private var widths

    let column: Int
    let alignment: HorizontalAlignment
    let width: ColumnWidth

    func body(content: Content) -> some View {
        let alignment = Alignment(horizontal: alignment, vertical: .center)
        switch (widths, width) {
        case (nil, _): content
        case (let widths?, .filling): content.frame(minWidth: widths[column], maxWidth: .infinity, alignment: alignment)
        case (let widths?, .fitted): content.fixedSize(horizontal: true, vertical: false).background { ColumnProbe(column: column) }.frame(width: widths[column], alignment: alignment)
        case (let widths?, .shared(let minimum, let priority)):
            IdealWidthProbe {
                content
                ColumnProbe(column: column)
            }.frame(minWidth: minimum, maxWidth: widths[column].map { ideal in max(ideal, minimum) }, alignment: alignment).layoutPriority(priority)
        }
    }
}

private struct ColumnProbe: View {
    let column: Int

    var body: some View { GeometryReader { proxy in Color.clear.preference(key: ColumnWidthsKey.self, value: [column: proxy.size.width]) }.allowsHitTesting(false).accessibilityHidden(true) }
}

private struct IdealWidthProbe: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize { subviews.first?.sizeThatFits(proposal) ?? .zero }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let ideal = subviews.first?.sizeThatFits(.unspecified).width ?? 0
        zip(subviews, [bounds.size, CGSize(width: ideal, height: 0)]).forEach { subview, size in subview.place(at: bounds.origin, proposal: ProposedViewSize(size)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var columnWidths: [Int: CGFloat]? }

extension View {
    public func alignedColumns() -> some View { modifier(AlignedColumns()) }

    public func alignedColumn(_ column: Int, alignment: HorizontalAlignment = .leading, width: ColumnWidth = .fitted) -> some View {
        modifier(AlignedColumn(column: column, alignment: alignment, width: width))
    }
}
