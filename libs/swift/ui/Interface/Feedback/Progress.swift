public import Foundation
public import OrderedCollections
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct TaskProgress: View {
    // --- [ITEMS]

    public struct Item: Sendable {
        public let title: Text
        public let detail: Text?

        public init(title: Text, detail: Text? = nil) {
            self.title = title
            self.detail = detail
        }
    }

    // --- [PRESENTATION]

    private struct Reveal: Hashable, Sendable {
        let operationID: UUID
        let delay: Duration
    }

    private struct DelayedIndicator<Indicator: View>: View {
        let delay: Duration
        let placeholder: Text
        let indicator: Indicator
        @State private var isVisible = false

        var body: some View {
            Group {
                if isVisible { indicator } else { placeholder }
            }
            .task {
                do {
                    try await Task.sleep(for: delay)
                    try Task.checkCancellation()
                    isVisible = true
                } catch {}
            }
            .onDisappear { isVisible = false }
        }
    }

    private let title: Text
    private let detail: Text?
    private let fraction: Double?
    private let activeItems: OrderedDictionary<UUID, Item>
    private let maximumActiveItems: Int
    private let reveal: Reveal?
    private let cancel: (@MainActor () -> Void)?
    @Environment(\.interfaceTheme) private var theme

    public init(
        _ title: Text,
        operationID: UUID,
        detail: Text? = nil,
        fraction: Double? = nil,
        activeItems: OrderedDictionary<UUID, Item> = [:],
        maximumActiveItems: Int = 3,
        delay: Duration = .zero,
        onCancel: (@MainActor () -> Void)? = nil,
    ) {
        self.title = title
        self.detail = detail
        self.fraction = fraction.flatMap { value in value.isFinite ? min(1, max(0, value)) : nil }
        self.activeItems = activeItems
        self.maximumActiveItems = max(0, maximumActiveItems)
        self.reveal = delay > .zero ? Reveal(operationID: operationID, delay: delay) : nil
        self.cancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
            if let reveal {
                DelayedIndicator(delay: reveal.delay, placeholder: title.font(theme.typography.heading), indicator: indicator)
                    .id(reveal)
            } else {
                indicator
            }

            detail
                .foregroundStyle(.secondary)
            let visibleItems = activeItems.elements.prefix(maximumActiveItems)
            ForEach(visibleItems, id: \.key) { item in
                LabeledContent {
                    item.value.detail
                } label: {
                    item.value.title
                }
            }
            let remaining = activeItems.count - visibleItems.count
            if remaining > 0 {
                Text("\(remaining) more in progress", bundle: .module, comment: "Active tasks omitted from a compact progress list.")
                    .foregroundStyle(.secondary)
            }
            if let cancel {
                Button(role: .cancel, action: cancel) {
                    Text("Cancel", bundle: .module)
                }
            }
        }
    }

    @ViewBuilder private var indicator: some View {
        if let fraction {
            ProgressView(value: fraction) {
                title.font(theme.typography.heading)
            } currentValueLabel: {
                Text(fraction, format: .percent.rounded(rule: .down).precision(.fractionLength(0)))
                    .monospacedDigit()
            }
            .progressViewStyle(.linear)
        } else {
            ProgressView {
                title.font(theme.typography.heading)
            }
            .progressViewStyle(.circular)
        }
    }
}

public struct WorkflowProgress: View {
    // --- [STATUS]

    public enum Phase: Sendable {
        case running(step: Int)
        case failed(step: Int)
        case complete
    }

    enum Marker: Equatable {
        case pending, running, failed, complete

        init(phase: Phase, index: Int, stepCount: Int) {
            let (current, active): (Int, Self) =
                switch phase {
                    case .running(let step): (step, .running)
                    case .failed(let step): (step, .failed)
                    case .complete: (stepCount, .complete)
                }
            let bounded = min(stepCount - 1, max(0, current))
            self = if active == .complete || index < bounded { .complete } else if index == bounded { active } else { .pending }
        }

        var symbol: String {
            switch self {
                case .pending: "circle"
                case .running: "circle.lefthalf.filled"
                case .failed: "exclamationmark.circle.fill"
                case .complete: "checkmark.circle.fill"
            }
        }

        var label: Text {
            switch self {
                case .pending: Text("Pending", bundle: .module)
                case .running: Text("In progress", bundle: .module)
                case .failed: Text("Failed", bundle: .module)
                case .complete: Text(.complete)
            }
        }
    }

    // --- [PRESENTATION]

    private let steps: [Text]
    private let phase: Phase
    @Environment(\.interfaceTheme) private var theme

    public init(_ steps: [Text], phase: Phase) {
        self.steps = steps
        self.phase = phase
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: theme.metrics.itemSpacing) { rows(axis: .horizontal) }
            VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) { rows(axis: .vertical) }
        }
    }

    private func rows(axis: Axis) -> some View {
        ForEach(steps.indices, id: \.self) { index in
            let status = Marker(phase: phase, index: index, stepCount: steps.count)
            let title = steps[index]
            let position = Text("\(Text(index + 1, format: .number)) of \(Text(steps.count, format: .number))", bundle: .module)
            Label {
                title
            } icon: {
                Image(systemName: status.symbol)
                    .foregroundStyle(status == .failed ? theme.colors[.destructive] : theme.colors.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(position): \(title)", bundle: .module))
            .accessibilityValue(status.label)

            if index != steps.indices.last {
                Image(systemName: axis == .horizontal ? "chevron.forward" : "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}
