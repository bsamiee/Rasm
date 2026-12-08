public import CoreFoundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PanelContent<Header: View, Content: View, Footer: View>: View {
    // --- [CONFIGURATION]

    private let maximumHeight: CGFloat?
    private let spacing: CGFloat
    private let header: Header
    private let content: Content
    private let footer: Footer

    public init(
        maximumHeight: CGFloat? = nil,
        spacing: CGFloat = 0,
        @ContentBuilder header: () -> Header = { EmptyView() },
        @ContentBuilder content: () -> Content,
        @ContentBuilder footer: () -> Footer = { EmptyView() },
    ) {
        self.maximumHeight = maximumHeight.flatMap { height in height < .infinity ? max(0, height) : nil }
        self.spacing = spacing
        self.header = header()
        self.content = content()
        self.footer = footer()
    }

    // --- [LAYOUT]

    @State private var bodyHeight: CGFloat?
    @State private var leadingBodyHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var viewport: ScrollViewportGeometry?

    public var body: some View {
        let chromeHeight = headerHeight + footerHeight
        let availableHeight = viewport?.availableHeight ?? 0
        let bodyRoom = availableHeight - chromeHeight
        let leadingHeight = leadingBodyHeight <= availableHeight ? leadingBodyHeight : 0
        let minimumBodyHeight = max(leadingHeight, headerHeight, footerHeight)
        let pinned: PinnedScrollableViews = bodyRoom > 0 && bodyRoom >= minimumBodyHeight ? [.sectionHeaders, .sectionFooters] : []
        let idealHeight = bodyHeight.map { $0 + chromeHeight + (viewport?.verticalInsets ?? 0) }

        FittedScrollViewport(idealHeight: idealHeight ?? maximumHeight, maximumHeight: maximumHeight) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: pinned) {
                    Section {
                        scrollContent
                    } header: {
                        chrome(header, spacingOn: .bottom, height: $headerHeight)
                    } footer: {
                        chrome(footer, spacingOn: .top, height: $footerHeight)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: ScrollViewportGeometry.self, of: ScrollViewportGeometry.init) { _, geometry in
                viewport = geometry
            }
        }
    }

    private var scrollContent: some View {
        Group(subviews: content) { subviews in
            let leadingID = subviews.first?.id
            VStack(alignment: .leading) {
                ForEach(subviews) { subview in
                    subview.background {
                        if subview.id == leadingID {
                            Color.clear
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                                .onGeometryChange(for: CGFloat.self, of: \.size.height) { leadingBodyHeight = $0 }
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { bodyHeight = $0 }
        }
    }

    private func chrome(_ view: some View, spacingOn edge: Edge.Set, height: Binding<CGFloat>) -> some View {
        Group(subviews: view) { subviews in
            VStack(alignment: .leading, spacing: spacing) { subviews }
                .padding(edge, subviews.isEmpty ? 0 : spacing)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height.wrappedValue = $0 }
        }
    }
}

struct ScrollViewportGeometry: Equatable, Sendable {
    let availableHeight: CGFloat
    let verticalInsets: CGFloat

    init(_ geometry: ScrollGeometry) {
        verticalInsets = geometry.contentInsets.top + geometry.contentInsets.bottom
        availableHeight = max(0, geometry.containerSize.height - verticalInsets)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

struct FittedScrollViewport: Layout {
    let idealHeight: CGFloat?
    let maximumHeight: CGFloat?
    var fillsAvailableHeight = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let scroll = subviews.first else { return .zero }
        let limit = max(0, min(proposal.height ?? .infinity, maximumHeight ?? .infinity))
        let preferred = limit == 0 || (fillsAvailableHeight && limit.isFinite) ? limit : idealHeight
        let natural = preferred ?? scroll.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)).height
        let height = max(0, min(natural, limit))
        let size = scroll.sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
        return CGSize(width: size.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: proposal.width, height: bounds.height))
    }
}
