public import Interaction
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FittedScrollPanel<Header: View, Content: View, Footer: View>: View {
    private let maximumHeight: CGFloat?
    private let spacing: CGFloat
    private let scrollerChrome: ScrollerChrome
    private let header: Header
    private let content: Content
    private let footer: Footer
    private let hasHeader: Bool
    private let hasFooter: Bool

    public init(
        maximumHeight: CGFloat? = nil,
        spacing: CGFloat = 0,
        scrollerChrome: ScrollerChrome = .overlayNoSlot,
        @ContentBuilder header: () -> Header,
        @ContentBuilder content: () -> Content,
        @ContentBuilder footer: () -> Footer = { EmptyView() },
    ) {
        self.maximumHeight = maximumHeight.flatMap { height in height.isFinite && height >= 0 ? height : nil }
        self.spacing = spacing.isFinite ? max(0, spacing) : 0
        self.scrollerChrome = scrollerChrome
        self.header = header()
        self.content = content()
        self.footer = footer()
        self.hasHeader = Header.self != EmptyView.self
        self.hasFooter = Footer.self != EmptyView.self
    }

    public var body: some View {
        let style = ScrollViewportStyle(
            scrollerChrome: scrollerChrome,
            elasticity: .clamped,
            sizing: .fitted(maxHeight: maximumHeight),
            axes: .vertical,
            edgeFadeStyle: .soft,
        )

        FittedPanelLayout(maximumHeight: maximumHeight) {
            ScrollHost(style: style) {
                VStack(alignment: .leading, spacing: spacing) {
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .safeAreaBar(edge: .top, spacing: hasHeader ? spacing : 0) {
                if hasHeader {
                    Group(subviews: header) { subviews in
                        if !subviews.isEmpty {
                            VStack(alignment: .leading, spacing: spacing) {
                                subviews
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .safeAreaBar(edge: .bottom, spacing: hasFooter ? spacing : 0) {
                if hasFooter {
                    Group(subviews: footer) { subviews in
                        if !subviews.isEmpty {
                            VStack(alignment: .leading, spacing: spacing) {
                                subviews
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }
}

extension FittedScrollPanel where Header == EmptyView {
    public init(
        maximumHeight: CGFloat? = nil,
        spacing: CGFloat = 0,
        scrollerChrome: ScrollerChrome = .overlayNoSlot,
        @ContentBuilder content: () -> Content,
        @ContentBuilder footer: () -> Footer = { EmptyView() },
    ) {
        self.init(
            maximumHeight: maximumHeight,
            spacing: spacing,
            scrollerChrome: scrollerChrome,
            header: { EmptyView() },
            content: content,
            footer: footer,
        )
    }
}

private struct FittedPanelLayout: Layout {
    let maximumHeight: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let heightCap = min(proposal.height ?? .infinity, maximumHeight ?? .infinity)
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let resolvedHeight = heightCap.isFinite ? min(natural.height, max(0, heightCap)) : natural.height
        let resolvedWidth = proposal.width.flatMap { width in width.isFinite ? width : nil } ?? natural.width
        return CGSize(width: max(0, resolvedWidth), height: max(0, resolvedHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height),
        )
    }
}
