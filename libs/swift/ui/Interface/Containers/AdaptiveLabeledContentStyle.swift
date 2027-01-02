private import Color
public import CoreGraphics
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SettingLabelStyle: LabelStyle {
    @Environment(\.reservesDisclosure) private var reservesDisclosure

    public func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.icon.alignedColumn(0)
            configuration.title
        }.disclosureInset(reservesDisclosure ?? false)
    }
}

public struct SettingRow<Content: View>: View {
    private let title: LocalizedStringResource
    private let symbol: String
    private let needsAttention: Bool
    private let detail: LocalizedStringResource?
    private let issue: NSError?
    private let content: Content

    public init(
        _ title: LocalizedStringResource, symbol: String, needsAttention: Bool = false, detail: LocalizedStringResource? = nil, issue: (any Error)? = nil, @ContentBuilder content: () -> Content
    ) { (self.title, self.symbol, self.needsAttention, self.detail, self.issue, self.content) = (title, symbol, needsAttention || issue != nil, detail, issue.map { $0 as NSError }, content()) }

    public var body: some View {
        LabeledContent {
            content
        } label: {
            Label {
                VStack(alignment: .leading) {
                    Text(title)
                    Group {
                        detail.map { Text($0) }
                        issue.map { Text(verbatim: $0.localizedDescription) }
                        (issue?.localizedRecoverySuggestion).map { Text(verbatim: $0) }
                    }.textRole(.callout).foregroundStyle(.theme(.secondary)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            } icon: {
                Glyph(.system(symbol)).foregroundStyle(.theme(needsAttention ? .info : .secondary))
            }.labelStyle(.setting)
        }
    }
}

public struct AdaptiveLabeledContentStyle: LabeledContentStyle {
    let contentLimit: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.prefersStackedText) private var prefersStackedText

    public func makeBody(configuration: Configuration) -> some View {
        let spacing = theme.spacing
        let stacked = VStackLayout(alignment: .leading, spacing: spacing.xs)
        let layout: AnyLayout =
            switch (prefersStackedText, contentLimit?.positiveFinite) {
            case (true, _): AnyLayout(stacked)
            case (false, let limit?): AnyLayout(LabeledRowLayout(contentLimit: limit, spacing: spacing.md, lineSpacing: spacing.xs))
            case (false, nil): AnyLayout(LayoutThatFits(in: .horizontal, HStackLayout(alignment: .firstTextBaseline, spacing: spacing.md), stacked))
            }
        layout {
            VStack(alignment: .leading, spacing: spacing.xxs) { configuration.label }.foregroundStyle(theme.colors.secondary)
            HStack(alignment: .firstTextBaseline, spacing: spacing.sm) { configuration.content }.foregroundStyle(theme.colors.primary)
        }
    }
}

private struct LabeledRowLayout: Layout {
    private struct Part {
        let view: LayoutSubview
        let proposal: ProposedViewSize
        let dimensions: ViewDimensions

        init(_ view: LayoutSubview, width: CGFloat?, height: CGFloat? = nil) {
            (self.view, proposal) = (view, ProposedViewSize(width: width, height: height))
            dimensions = view.dimensions(in: proposal)
        }

        var above: CGFloat { dimensions[VerticalAlignment.firstTextBaseline] }
        var below: CGFloat { dimensions.height - above }
    }

    private struct Arrangement {
        let size: CGSize
        let parts: [(part: Part, origin: CGPoint)]
    }

    let contentLimit: CGFloat
    let spacing: CGFloat
    let lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize { arranged(in: proposal, subviews).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        arranged(in: proposal, subviews).parts.forEach { part, origin in part.view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: part.proposal) }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in _: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGFloat? {
        guide.combineExplicit(arranged(in: proposal, subviews).parts.map { part, origin in part.dimensions[explicit: guide].map { origin.x + $0 } })
    }

    func explicitAlignment(of guide: VerticalAlignment, in _: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGFloat? {
        guide.combineExplicit(arranged(in: proposal, subviews).parts.map { part, origin in part.dimensions[explicit: guide].map { origin.y + $0 } })
    }

    private func arranged(in proposal: ProposedViewSize, _ subviews: Subviews) -> Arrangement {
        let width = proposal.width.flatMap { width in width.isFinite ? max(0, width) : nil }
        let available = width.map { width in max(0, width - spacing) }
        let limit = available.map { room in min(room * contentLimit, max(0, room - subviews[0].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width)) }
        let content = Part(subviews[1], width: limit, height: proposal.height)
        let remaining = available.map { room in max(0, room - content.dimensions.width) }
        let label = Part(subviews[0], width: remaining, height: proposal.height)
        let fits = content.dimensions.width <= limit ?? .infinity && label.dimensions.width <= remaining ?? .infinity
        let ascent = max(label.above, content.above)
        let filled = width ?? label.dimensions.width + spacing + content.dimensions.width
        let row = Arrangement(
            size: CGSize(width: filled, height: ascent + max(label.below, content.below)),
            parts: [(label, CGPoint(x: 0, y: ascent - label.above)), (content, CGPoint(x: filled - content.dimensions.width, y: ascent - content.above))])
        return fits ? row : stacked(within: width, subviews)
    }

    private func stacked(within width: CGFloat?, _ subviews: Subviews) -> Arrangement {
        let (label, content) = (Part(subviews[0], width: width), Part(subviews[1], width: width))
        let top = label.dimensions.height + lineSpacing
        let size = CGSize(width: max(width ?? 0, label.dimensions.width, content.dimensions.width), height: top + content.dimensions.height)
        return Arrangement(size: size, parts: [(label, .zero), (content, CGPoint(x: 0, y: top))])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LabelStyle where Self == SettingLabelStyle { public static var setting: Self { Self() } }

extension LabeledContentStyle where Self == AdaptiveLabeledContentStyle { public static func adaptive(contentLimit: CGFloat? = nil) -> Self { Self(contentLimit: contentLimit) } }
