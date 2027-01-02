private import CasePathsCore
public import Color
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

    public var body: some View {
        Group {
            switch layout {
            case .vertical(let placement): timeline(timePlacement: prefersStackedText && placement == .inline ? .below : placement)
            case .horizontal where prefersStackedText: timeline(timePlacement: .below)
            case .horizontal:
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 0) { ForEach(steps.enumerated(), id: \.element.id) { offset, step in column(step, offset: offset) } }
                    markers
                    VStack(alignment: .leading, spacing: 0) { rows(timePlacement: .below) }
                }
            }
        }.accessibilityElement(children: .contain)
    }

    private var markSize: CGFloat { theme.steps.markSize ?? (theme.typography.font(for: theme.progress.labelRole(for: controlSize)).resolve(in: fontContext).pointSize + 2 * theme.spacing.xxs) }
    private var connectorThickness: CGFloat { theme.steps.connectorWidth ?? hairline }
    private var connectorGap: CGFloat { theme.steps.connectorGap ?? theme.spacing.xs }

    private var markers: some View {
        let size = markSize
        return VStack(spacing: theme.spacing.xs) {
            HStack(spacing: connectorGap) {
                ForEach(steps.enumerated(), id: \.element.id) { offset, step in
                    let state = status(step)
                    offset == 0
                        ? nil
                        : Rectangle().fill(theme.colors[connection(at: offset - 1)]).frame(minWidth: theme.spacing.sm, maxWidth: .infinity).frame(height: connectorThickness).accessibilityHidden(true)
                    mark(state, for: step, size: size).accessibilityRepresentation {
                        VStack {
                            content(step)
                            stamp(step)
                        }.accessibilityElement(children: .combine).accessibilityValue(readout(of: state, at: offset))
                    }
                }
            }
            steps.first { status($0) == .current }.map { content($0).font(theme.typography.caption).accessibilityHidden(true) }
        }
    }

    private func timeline(timePlacement: StepProgressLayout.TimePlacement) -> some View { LazyVStack(alignment: .leading, spacing: 0) { rows(timePlacement: timePlacement) } }

    private func rows(timePlacement: StepProgressLayout.TimePlacement) -> some View {
        ForEach(steps.enumerated(), id: \.element.id) { offset, step in row(step, timePlacement: timePlacement, offset: offset) }
    }

    private func row(_ step: Steps.Element, timePlacement: StepProgressLayout.TimePlacement, offset: Int) -> some View {
        let state = status(step)
        let (spacing, inset, size) = (theme.spacing.item, theme.spacing.xs, markSize)
        let stacked = AnyLayout(VStackLayout(alignment: .leading, spacing: theme.spacing.xxs))
        let (layout, timeWidth, stampWidth, stampAlignment): (AnyLayout, CGFloat?, CGFloat?, Alignment) =
            switch timePlacement {
            case .inline: (AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: theme.spacing.sm)), nil, .infinity, .trailing)
            case .leading(let width): (stacked, width.positiveFinite, nil, .leading)
            case .below: (stacked, nil, nil, .leading)
            }

        return HStack(alignment: .top, spacing: spacing) {
            timeWidth.map { width in ZStack { stamp(step) }.frame(width: width, alignment: .trailing) }
            mark(state, for: step, size: size).accessibilityHidden(true)
            layout {
                content(step)
                timeWidth == nil ? stamp(step)?.frame(maxWidth: stampWidth, alignment: stampAlignment) : nil
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, inset).background(alignment: .topLeading) {
            VStack(spacing: size) {
                Rectangle().fill(theme.colors[connection(at: offset - 1)]).frame(height: inset).opacity(offset > 0 ? 1 : 0)
                Rectangle().fill(theme.colors[connection(after: state)]).opacity(offset + 1 < steps.count ? 1 : 0)
            }.frame(width: connectorThickness).frame(width: size).padding(.leading, timeWidth.map { width in width + spacing } ?? 0).allowsHitTesting(false).accessibilityHidden(true)
        }.accessibilityElement(children: .combine).accessibilityValue(readout(of: state, at: offset))
    }

    private func column(_ step: Steps.Element, offset: Int) -> some View {
        let (state, size) = (status(step), markSize)
        return VStack(spacing: theme.spacing.xs) {
            mark(state, for: step, size: size).accessibilityHidden(true)
            content(step).font(theme.typography.caption).multilineTextAlignment(.center)
            stamp(step, role: .caption2)
        }.frame(maxWidth: .infinity).background(alignment: .top) {
            HStack(spacing: size + 2 * connectorGap) {
                Rectangle().fill(theme.colors[connection(at: offset - 1)]).opacity(offset > 0 ? 1 : 0)
                Rectangle().fill(theme.colors[connection(after: state)]).opacity(offset + 1 < steps.count ? 1 : 0)
            }.frame(height: connectorThickness).padding(.top, (size - connectorThickness) / 2).allowsHitTesting(false).accessibilityHidden(true)
        }.accessibilityElement(children: .combine).accessibilityValue(readout(of: state, at: offset))
    }

    private func mark(_ status: StepStatus, for step: Steps.Element, size: CGFloat) -> some View {
        let style = theme.steps[status]
        let image = differentiateWithoutColor ? nil : artwork(step)
        return (image ?? style.symbol.resolved.image).resizable().scaledToFit().foregroundStyle(theme.colors[style.role]).frame(width: size, height: size)
    }

    private func stamp(_ step: Steps.Element, role: Typography.Role = .caption) -> Text? { time(step)?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary) }

    private func connection(at offset: Int) -> SolvedColorScheme.Role { offset < 0 ? .border : connection(after: status(steps[steps.index(steps.startIndex, offsetBy: offset)])) }

    private func connection(after step: StepStatus) -> SolvedColorScheme.Role { theme.steps.connectors[step] ?? (step == .complete ? theme.steps[step].role : .border) }

    private func readout(of status: StepStatus, at offset: Int) -> Text {
        let position = Text("\(Text(offset + 1, format: .number)) of \(Text(steps.count, format: .number))", bundle: .module)
        return Text("\(position): \(Text(theme.steps[status].label))", bundle: .module)
    }
}

public enum StepStatus: Hashable, CaseIterable, Sendable {
    case upcoming
    case current
    case complete
    case error

    fileprivate var style: StatusStyle {
        switch self {
        case .upcoming: StatusStyle(role: .secondary, symbol: .init("circle"), label: .upcoming)
        case .current: StatusStyle(role: .accent, symbol: .init("circle.inset.filled"), label: .current)
        case .complete: StatusStyle(role: .success, symbol: .init("checkmark.circle.fill"), label: .complete)
        case .error: StatusStyle(role: .destructive, symbol: .init("exclamationmark.circle.fill"), label: .error)
        }
    }
}

public enum StepProgressLayout: Hashable, Sendable {
    public enum TimePlacement: Hashable, Sendable {
        case below
        case inline
        case leading(width: CGFloat)
    }

    case vertical(timePlacement: TimePlacement = .below)
    case horizontal
}

@MemberwiseInit(.public) public struct StepProgressMetrics: Hashable, Sendable {
    public var markSize: CGFloat? = nil
    public var connectorWidth: CGFloat? = nil
    public var connectorGap: CGFloat? = nil
    public var styles: [StepStatus: StatusStyle] = [:]
    public var connectors: [StepStatus: SolvedColorScheme.Role] = [:]

    public subscript(_ status: StepStatus) -> StatusStyle {
        get { styles[status] ?? status.style }
        set { styles[status] = newValue }
    }
}
