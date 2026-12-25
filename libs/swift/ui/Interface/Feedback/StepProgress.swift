internal import Color
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum StepStatus: Hashable, CaseIterable, Sendable {
    case upcoming
    case current
    case complete
    case error

    var traits: (symbol: String, role: SolvedColorScheme.Role, label: LocalizedStringResource) {
        switch self {
        case .upcoming: ("circle", .secondary, .upcoming)
        case .current: ("circle.inset.filled", .accent, .current)
        case .complete: ("checkmark.circle.fill", .success, .complete)
        case .error: ("exclamationmark.circle.fill", .destructive, .error)
        }
    }
}

public enum StepTimePlacement: Hashable, Sendable {
    case below
    case inline
    case leading(width: CGFloat)
}

public enum StepProgressLayout: Hashable, Sendable {
    case vertical(timePlacement: StepTimePlacement = .below)
    case horizontal
}

@MemberwiseInit(.public) public struct StepProgressMetrics: Hashable, Sendable {
    public var markSize: CGFloat? = nil
    public var connectorWidth: CGFloat? = nil
    public var connectorGap: CGFloat? = nil
}

public struct StepProgress<Steps: RandomAccessCollection, StepContent: View>: View where Steps.Element: Identifiable {
    private let steps: Steps
    private let layout: StepProgressLayout
    private let status: (Steps.Element) -> StepStatus
    private let time: (Steps.Element) -> Text?
    private let artwork: (Steps.Element) -> Image?
    private let content: (Steps.Element) -> StepContent

    @Environment(\.prefersStackedText) private var prefersStackedText
    @Environment(\.controlSize) private var controlSize
    @Environment(\.theme) private var theme
    @Environment(\.theme.steps) private var metrics
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    public init(
        _ steps: Steps, layout: StepProgressLayout = .vertical(), status: @escaping (Steps.Element) -> StepStatus, time: @escaping (Steps.Element) -> Text? = { _ in nil },
        artwork: @escaping (Steps.Element) -> Image? = { _ in nil }, @ContentBuilder content: @escaping (Steps.Element) -> StepContent
    ) {
        self.steps = steps
        self.layout = layout
        self.status = status
        self.time = time
        self.artwork = artwork
        self.content = content
    }

    private var markSize: CGFloat { metrics.markSize ?? (theme.typography.font(for: MeterStyle.labelRole(for: controlSize)).resolve(in: fontContext).pointSize + 2 * theme.spacing.xxs) }

    private var connectorThickness: CGFloat { metrics.connectorWidth ?? hairline }

    public var body: some View {
        Group {
            switch (layout, prefersStackedText) {
            case (.vertical(let placement), false): timeline(timePlacement: placement)
            case (.vertical, true): timeline(timePlacement: .below)
            case (.horizontal, true): timeline(timePlacement: .below)
            case (.horizontal, false):
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 0) { ForEach(steps.enumerated(), id: \.element.id) { offset, step in column(step, offset: offset) } }
                    markers
                    timeline(timePlacement: .below)
                }
            }
        }.accessibilityElement(children: .contain)
    }

    private var markers: some View {
        VStack(spacing: theme.spacing.xs) {
            HStack(spacing: metrics.connectorGap ?? theme.spacing.xs) {
                ForEach(steps.enumerated(), id: \.element.id) { offset, step in
                    offset == 0
                        ? nil
                        : Rectangle().fill(theme.colors[connection(at: offset - 1)]).frame(minWidth: theme.spacing.sm, maxWidth: .infinity).frame(height: connectorThickness).accessibilityHidden(true)
                    mark(status(step), for: step).accessibilityHidden(false).accessibilityRepresentation { content(step).accessibilityValue(readout(of: status(step), at: offset)) }
                }
            }
            steps.first { status($0) == .current }.map { content($0).font(theme.typography.caption).accessibilityHidden(true) }
        }
    }

    private func timeline(timePlacement: StepTimePlacement) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) { ForEach(steps.enumerated(), id: \.element.id) { offset, step in row(step, timePlacement: timePlacement, offset: offset) } }
    }

    private func row(_ step: Steps.Element, timePlacement: StepTimePlacement, offset: Int) -> some View {
        let state = status(step)
        let (spacing, inset) = (theme.spacing.item, theme.spacing.xs)
        let timeWidth: CGFloat? =
            switch timePlacement {
            case .leading(let width) where width.isFinite && width > 0: width
            case .leading, .below, .inline: nil
            }

        return HStack(alignment: .top, spacing: spacing) {
            timeWidth.map { width in ZStack { stamp(step) }.frame(width: width, alignment: .trailing) }
            mark(state, for: step)
            let (layout, stampWidth, stampAlignment): (AnyLayout, CGFloat?, Alignment) =
                switch timePlacement {
                case .inline: (AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: theme.spacing.sm)), .infinity, .trailing)
                case .leading, .below: (AnyLayout(VStackLayout(alignment: .leading, spacing: theme.spacing.xxs)), nil, .leading)
                }
            layout {
                content(step)
                timeWidth == nil ? stamp(step)?.frame(maxWidth: stampWidth, alignment: stampAlignment) : nil
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, inset).background(alignment: .topLeading) {
            VStack(spacing: markSize) {
                Rectangle().fill(theme.colors[connection(at: offset - 1)]).frame(height: inset).opacity(offset > 0 ? 1 : 0)
                Rectangle().fill(theme.colors[state == .complete ? .success : .border]).opacity(offset + 1 < steps.count ? 1 : 0)
            }.frame(width: connectorThickness).frame(width: markSize).padding(.leading, timeWidth.map { width in width + spacing } ?? 0).allowsHitTesting(false).accessibilityHidden(true)
        }.accessibilityElement(children: .combine).accessibilityValue(readout(of: state, at: offset))
    }

    private func column(_ step: Steps.Element, offset: Int) -> some View {
        let state = status(step)
        let connectorGap = metrics.connectorGap ?? theme.spacing.xs
        return VStack(spacing: theme.spacing.xs) {
            mark(state, for: step)
            content(step).font(theme.typography.caption).multilineTextAlignment(.center)
            stamp(step, role: .caption2)
        }.frame(maxWidth: .infinity).background(alignment: .top) {
            HStack(spacing: markSize + 2 * connectorGap) {
                Rectangle().fill(theme.colors[connection(at: offset - 1)]).opacity(offset > 0 ? 1 : 0)
                Rectangle().fill(theme.colors[state == .complete ? .success : .border]).opacity(offset + 1 < steps.count ? 1 : 0)
            }.frame(height: connectorThickness).padding(.top, (markSize - connectorThickness) / 2).allowsHitTesting(false).accessibilityHidden(true)
        }.accessibilityElement(children: .combine).accessibilityValue(readout(of: state, at: offset))
    }

    private func mark(_ status: StepStatus, for step: Steps.Element) -> some View {
        let traits = status.traits
        let size = markSize
        let image = differentiateWithoutColor ? nil : artwork(step)
        return (image ?? Image(systemName: traits.symbol)).resizable().scaledToFit().foregroundStyle(theme.colors[traits.role]).frame(width: size, height: size).accessibilityHidden(true)
    }

    private func stamp(_ step: Steps.Element, role: Typography.Role = .caption) -> Text? { time(step)?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary) }

    private func connection(at offset: Int) -> SolvedColorScheme.Role { (offset >= 0 && status(steps[steps.index(steps.startIndex, offsetBy: offset)]) == .complete) ? .success : .border }

    private func readout(of status: StepStatus, at offset: Int) -> Text {
        let position = Text("\(Text(offset + 1, format: .number)) of \(Text(steps.count, format: .number))", bundle: .module)
        return Text("\(position): \(Text(status.traits.label))", bundle: .module)
    }
}
