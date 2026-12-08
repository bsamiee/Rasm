public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct InspectorProperties<Header: View, Properties: View>: View {
    private let header: Header
    private let properties: Properties
    @Environment(\.interfaceTheme) private var theme

    public init(
        @ViewBuilder header: () -> Header = { EmptyView() },
        @ViewBuilder properties: () -> Properties,
    ) {
        self.header = header()
        self.properties = properties()
    }

    public var body: some View {
        Form {
            ForEach(subviews: header) { heading in
                heading.accessibilityAddTraits(.isHeader)
            }
            properties
        }
        .labeledContentStyle(AdaptiveLabeledContentStyle())
        .formStyle(.grouped)
        .controlSize(.small)
        .contentMargins(.horizontal, theme.metrics.contentPadding, for: .scrollContent)
    }
}
