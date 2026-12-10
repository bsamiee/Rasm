internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum AlignedColumnSizing: Hashable, Sendable {
    case fit
    case flexible
}

private struct AlignedColumnWidthPreferenceKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: max)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable
public final class AlignedColumnMetrics {
    public private(set) var widths: [Int: CGFloat] = [:]

    public init() {}

    func update(with measured: [Int: CGFloat]) {
        if measured != widths { widths = measured }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func alignedColumn(
        _ column: Int,
        alignment: HorizontalAlignment = .leading,
        sizing: AlignedColumnSizing = .fit,
    ) -> some View {
        modifier(AlignedColumnWidthReporter(column: column, alignment: alignment, sizing: sizing))
    }

    public func alignedColumnGroup() -> some View {
        modifier(AlignedColumnGroupModifier())
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct AlignedColumnGroupModifier: ViewModifier {
    @State private var metrics = AlignedColumnMetrics()

    func body(content: Content) -> some View {
        content
            .environment(metrics)
            .onPreferenceChange(AlignedColumnWidthPreferenceKey.self) { measured in
                metrics.update(with: measured)
            }
            .transformPreference(AlignedColumnWidthPreferenceKey.self) { $0 = [:] }
    }
}

private struct AlignedColumnWidthReporter: ViewModifier {
    let column: Int
    let alignment: HorizontalAlignment
    let sizing: AlignedColumnSizing

    @Environment(AlignedColumnMetrics.self) private var metrics: AlignedColumnMetrics?
    func body(content: Content) -> some View {
        let width = metrics?.widths[column]
        let frameAlignment = Alignment(horizontal: alignment, vertical: .center)
        switch sizing {
            case .fit:
                content
                    .fixedSize(horizontal: true, vertical: false)
                    .background {
                        if metrics != nil {
                            GeometryReader { geometry in
                                let measured = geometry.size.width
                                Color.clear.preference(
                                    key: AlignedColumnWidthPreferenceKey.self,
                                    value: measured.isFinite && measured >= 0 ? [column: measured] : [:],
                                )
                            }
                        }
                    }
                    .frame(minWidth: width, maxWidth: width, alignment: frameAlignment)
            case .flexible:
                content.frame(minWidth: width, maxWidth: .infinity, alignment: frameAlignment)
        }
    }
}
