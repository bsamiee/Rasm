public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum AlignedColumnSizing: Hashable, Sendable {
    case fit
    case flexible
}

private struct AlignedColumnWidthsKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) { value.merge(nextValue(), uniquingKeysWith: max) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var alignedColumnWidths: [Int: CGFloat]? }

extension View {
    public func alignedColumn(_ column: Int, alignment: HorizontalAlignment = .leading, sizing: AlignedColumnSizing = .fit) -> some View {
        modifier(AlignedColumnWidthReporter(column: column, alignment: alignment, sizing: sizing))
    }

    public func alignedColumnGroup() -> some View { modifier(AlignedColumnGroupModifier()) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct AlignedColumnGroupModifier: ViewModifier {
    @State private var widths: [Int: CGFloat] = [:]

    func body(content: Content) -> some View {
        content.environment(\.alignedColumnWidths, widths).onPreferenceChange(AlignedColumnWidthsKey.self) { updated in
            switch updated == widths ? nil as [Int: CGFloat]? : updated {
            case let next?: widths = next
            case nil: break
            }
        }.transformPreference(AlignedColumnWidthsKey.self) { $0 = [:] }
    }
}

private struct AlignedColumnWidthReporter: ViewModifier {
    let column: Int
    let alignment: HorizontalAlignment
    let sizing: AlignedColumnSizing

    @Environment(\.alignedColumnWidths) private var widths

    func body(content: Content) -> some View {
        let width = widths?[column]
        let frameAlignment = Alignment(horizontal: alignment, vertical: .center)
        switch (sizing, widths) {
        case (.fit, nil), (.flexible, nil): content
        case (.fit, _?):
            content.fixedSize(horizontal: true, vertical: false).background {
                GeometryReader { geometry in
                    let width = geometry.size.width
                    Color.clear.preference(key: AlignedColumnWidthsKey.self, value: width.isFinite && width >= 0 ? [column: width] : [:])
                }
            }.frame(minWidth: width, maxWidth: width, alignment: frameAlignment)
        case (.flexible, _?): content.frame(minWidth: width, maxWidth: .infinity, alignment: frameAlignment)
        }
    }
}
