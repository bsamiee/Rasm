public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ColumnWidth: Hashable, Sendable {
    case fitted
    case filling
    case shared(minimum: CGFloat = 0, priority: Double = 0)

    fileprivate func limits(sharing ideal: CGFloat?) -> (minimum: CGFloat?, maximum: CGFloat?, priority: Double) {
        switch self {
        case .fitted: (ideal, ideal, 0)
        case .filling: (ideal, .infinity, 0)
        case .shared(let minimum, let priority): (minimum, ideal.map { ideal in max(ideal, minimum) }, priority)
        }
    }
}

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
    @State private var ideal: CGFloat?

    let column: Int
    let alignment: HorizontalAlignment
    let width: ColumnWidth

    func body(content: Content) -> some View {
        switch widths {
        case nil: content
        case let widths?:
            let limits = width.limits(sharing: widths[column])
            let reports = width != .filling
            content.reportsIdealWidth({ ideal = $0 }, enabled: reports).preference(key: ColumnWidthsKey.self, value: reports ? ideal.map { [column: $0] } ?? [:] : [:]).frame(
                minWidth: limits.minimum, maxWidth: limits.maximum, alignment: Alignment(horizontal: alignment, vertical: .center)
            ).layoutPriority(limits.priority)
        }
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
