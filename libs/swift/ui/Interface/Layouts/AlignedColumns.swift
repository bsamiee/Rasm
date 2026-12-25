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

private struct AlignedColumn: ViewModifier {
    @Environment(\.columnWidths) private var widths

    let column: Int
    let alignment: HorizontalAlignment
    let fills: Bool

    func body(content: Content) -> some View {
        let alignment = Alignment(horizontal: alignment, vertical: .center)
        switch (widths, fills) {
        case (nil, _): content
        case (let widths?, true): content.frame(minWidth: widths[column], maxWidth: .infinity, alignment: alignment)
        case (let widths?, false):
            content.fixedSize(horizontal: true, vertical: false).background { GeometryReader { Color.clear.preference(key: ColumnWidthsKey.self, value: [column: $0.size.width]) } }.frame(
                width: widths[column], alignment: alignment)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var columnWidths: [Int: CGFloat]? }

extension View {
    public func alignedColumns() -> some View { modifier(AlignedColumns()) }

    public func alignedColumn(_ column: Int, alignment: HorizontalAlignment = .leading, fills: Bool = false) -> some View {
        modifier(AlignedColumn(column: column, alignment: alignment, fills: fills))
    }
}
