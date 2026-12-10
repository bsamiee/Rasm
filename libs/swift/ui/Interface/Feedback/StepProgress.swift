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
        _ steps: Steps,
        layout: StepProgressLayout = .vertical(),
        status: @escaping (Steps.Element) -> StepStatus,
        time: @escaping (Steps.Element) -> Text? = { _ in nil },
        @ContentBuilder content: @escaping (Steps.Element) -> StepContent,
    ) {
        self.steps = steps
        self.layout = layout
        self.status = status
        self.time = time
        self.content = content
    }

    public var body: some View {
        let enumerated = Array(steps.enumerated())
        Group {
            switch layout {
                case .vertical(let timePlacement):
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(enumerated, id: \.element.id) { offset, step in
                            verticalRow(
                                step,
                                placement: timePlacement,
                                isFirst: offset == 0,
                                isLast: offset == enumerated.count - 1,
                            )
                        }
                    }
                case .horizontal:
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(enumerated, id: \.element.id) { offset, step in
                            horizontalStep(
                                step,
                                offset: offset,
                                total: enumerated.count,
                                isLast: offset == enumerated.count - 1,
                            )
                        }
                    }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func verticalRow(
        _ step: Steps.Element,
        placement: StepTimePlacement,
        isFirst: Bool,
        isLast: Bool,
    ) -> some View {
        let traits = status(step).traits
        let compact = controlSize == .small || controlSize == .mini
        let markSize: CGFloat = compact ? 15 : 20
        let inset: CGFloat = compact ? 4 : 6
        let spacing = theme.spacing.item
        let leadingWidth: CGFloat? =
            switch placement {
                case .leading(let width): max(0, width)
                case .below, .inline: nil
            }
        let stamp = time(step)

        return HStack(alignment: .top, spacing: spacing) {
            if let leadingWidth {
                Group {
                    if let stamp {
                        stamp
                            .font(theme.typography.caption)
                            .foregroundStyle(theme.colors.secondary)
                    }
                }
                .frame(width: leadingWidth, alignment: .trailing)
            }
            HStack(alignment: .top, spacing: spacing) {
                Image(systemName: traits.symbol)
                    .font(.system(size: markSize))
                    .foregroundStyle(theme.colors[traits.role])
                    .frame(width: markSize, height: markSize)
                    .accessibilityHidden(true)
                switch placement {
                    case .below:
                        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                            content(step)
                            if let stamp {
                                stamp
                                    .font(theme.typography.caption)
                                    .foregroundStyle(theme.colors.secondary)
                            }
                        }
                    case .inline:
                        HStack(alignment: .firstTextBaseline) {
                            content(step)
                            Spacer(minLength: 0)
                            if let stamp {
                                stamp
                                    .font(theme.typography.caption)
                                    .foregroundStyle(theme.colors.secondary)
                            }
                        }
                    case .leading:
                        content(step)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, inset)
        .background(alignment: .topLeading) {
            VStack(spacing: 0) {
                Rectangle().fill(theme.colors.border).frame(height: inset).opacity(isFirst ? 0 : 1)
                Color.clear.frame(height: markSize)
                Rectangle().fill(theme.colors.border).opacity(isLast ? 0 : 1)
            }
            .frame(width: pixelLength)
            .frame(width: markSize)
            .padding(.leading, leadingWidth.map { width in width + spacing } ?? 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(traits.label))
    }

    private func horizontalStep(
        _ step: Steps.Element,
        offset: Int,
        total: Int,
        isLast: Bool,
    ) -> some View {
        let stepStatus = status(step)
        let traits = stepStatus.traits
        let markSize: CGFloat = controlSize == .small || controlSize == .mini ? 16 : 20

        return HStack(alignment: .top, spacing: 0) {
            VStack(spacing: theme.spacing.xs) {
                Image(systemName: traits.symbol)
                    .font(.system(size: markSize))
                    .foregroundStyle(theme.colors[traits.role])
                    .frame(width: markSize, height: markSize)
                    .accessibilityHidden(true)
                content(step)
                    .font(theme.typography.caption)
                    .multilineTextAlignment(.center)
                if let stamp = time(step) {
                    stamp
                        .font(theme.typography.caption2)
                        .foregroundStyle(theme.colors.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                Text(
                    "\(Text("\(Text(offset + 1, format: .number)) of \(Text(total, format: .number))", bundle: .module)): \(Text(traits.label))",
                    bundle: .module,
                )
            )

            if !isLast {
                Rectangle()
                    .fill(stepStatus == .complete ? theme.colors.success : theme.colors.border)
                    .frame(height: pixelLength)
                    .frame(maxWidth: .infinity)
                    .padding(.top, markSize * 0.5)
                    .padding(.horizontal, theme.spacing.xs)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: isLast ? nil : .infinity, alignment: .leading)
    }
}
