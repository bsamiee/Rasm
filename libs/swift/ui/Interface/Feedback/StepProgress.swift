internal import Appearance
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum StepStatus: Hashable, CaseIterable, Sendable {
    case upcoming
    case current
    case complete
    case error

    var traits: (symbol: String, role: Palette.Role, label: LocalizedStringResource) {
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

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct StepProgress<Steps: RandomAccessCollection, StepContent: View>: View where Steps.Element: Identifiable {
    private let steps: Steps
    private let layout: StepProgressLayout
    private let status: (Steps.Element) -> StepStatus
    private let time: (Steps.Element) -> Text?
    private let content: (Steps.Element) -> StepContent

    @Environment(\.controlSize) private var controlSize
    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength

    public init(
        _ steps: Steps, layout: StepProgressLayout = .vertical(), status: @escaping (Steps.Element) -> StepStatus, time: @escaping (Steps.Element) -> Text? = { _ in nil },
        @ContentBuilder content: @escaping (Steps.Element) -> StepContent
    ) {
        self.steps = steps
        self.layout = layout
        self.status = status
        self.time = time
        self.content = content
    }

    public var body: some View {
        let count = steps.count
        Group {
            switch layout {
            case .vertical(let placement):
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(steps.enumerated(), id: \.element.id) { offset, step in row(step, timePlacement: placement, isFirst: offset == 0, isLast: offset == count - 1) }
                }
            case .horizontal: HStack(alignment: .top, spacing: 0) { ForEach(steps.enumerated(), id: \.element.id) { offset, step in column(step, position: offset + 1, count: count) } }
            }
        }.accessibilityElement(children: .contain)
    }

    private var isCompact: Bool { controlSize == .small || controlSize == .mini }

    private func mark(_ status: StepStatus, size: CGFloat) -> some View {
        Image(systemName: status.traits.symbol).font(.system(size: size)).foregroundStyle(theme.colors[status.traits.role]).frame(width: size, height: size).accessibilityHidden(true)
    }

    private func stamp(_ step: Steps.Element, role: Typography.Role = .caption) -> Text? { time(step)?.font(theme.typography.font(for: role)).foregroundStyle(theme.colors.secondary) }

    private func row(_ step: Steps.Element, timePlacement: StepTimePlacement, isFirst: Bool, isLast: Bool) -> some View {
        let state = status(step)
        let (markSize, inset): (CGFloat, CGFloat) = isCompact ? (15, 4) : (20, 6)
        let spacing = theme.spacing.item
        let timeWidth: CGFloat? =
            switch timePlacement {
            case .leading(let width): max(0, width)
            case .below, .inline: nil
            }

        return HStack(alignment: .top, spacing: spacing) {
            timeWidth.map { width in ZStack { stamp(step) }.frame(width: width, alignment: .trailing) }
            mark(state, size: markSize)
            switch timePlacement {
            case .below:
                VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                    content(step)
                    stamp(step)
                }
            case .inline:
                HStack(alignment: .firstTextBaseline) {
                    content(step)
                    Spacer(minLength: 0)
                    stamp(step)
                }
            case .leading: content(step)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, inset).background(alignment: .topLeading) {
            VStack(spacing: markSize) {
                Rectangle().frame(height: inset).opacity(isFirst ? 0 : 1)
                Rectangle().opacity(isLast ? 0 : 1)
            }.foregroundStyle(theme.colors.border).frame(width: pixelLength).frame(width: markSize).padding(.leading, timeWidth.map { width in width + spacing } ?? 0).allowsHitTesting(false)
        }.accessibilityElement(children: .combine).accessibilityValue(Text(state.traits.label))
    }

    private func column(_ step: Steps.Element, position: Int, count: Int) -> some View {
        let state = status(step)
        let markSize: CGFloat = isCompact ? 16 : 20
        let isLast = position == count

        return HStack(alignment: .top, spacing: 0) {
            VStack(spacing: theme.spacing.xs) {
                mark(state, size: markSize)
                content(step).font(theme.typography.caption).multilineTextAlignment(.center)
                stamp(step, role: .caption2)
            }.accessibilityElement(children: .combine).accessibilityValue(
                Text("\(Text("\(Text(position, format: .number)) of \(Text(count, format: .number))", bundle: .module)): \(Text(state.traits.label))", bundle: .module))
            isLast
                ? nil
                : Rectangle().fill(theme.colors[state == .complete ? .success : .border]).frame(height: pixelLength).frame(maxWidth: .infinity).padding(.top, markSize / 2).padding(
                    .horizontal, theme.spacing.xs)
        }.frame(maxWidth: isLast ? nil : .infinity, alignment: .leading)
    }
}
