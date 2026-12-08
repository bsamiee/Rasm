import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum TimelineStatus: Sendable {
    case upcoming
    case current
    case complete
    case error

    var appearance: (symbol: String, color: InterfacePalette.Role, label: LocalizedStringResource) {
        switch self {
            case .upcoming: ("circle", .secondary, .upcoming)
            case .current: ("circle.inset.filled", .accent, .current)
            case .complete: ("checkmark.circle.fill", .success, .complete)
            case .error: ("exclamationmark.circle.fill", .destructive, .error)
        }
    }
}

public enum TimelineTimePlacement: Sendable {
    case below
    case inline
    case leading(width: CGFloat)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct Timeline<Events: RandomAccessCollection, EventContent: View>: View where Events.Element: Identifiable {
    // --- [CONFIGURATION]
    private let events: Events
    private let placement: TimelineTimePlacement
    private let status: (Events.Element) -> TimelineStatus
    private let time: (Events.Element) -> Text?
    private let content: (Events.Element) -> EventContent
    @Environment(\.controlSize) private var controlSize
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.pixelLength) private var pixelLength

    public init(
        _ events: Events,
        timePlacement: TimelineTimePlacement = .below,
        status: @escaping (Events.Element) -> TimelineStatus,
        time: @escaping (Events.Element) -> Text? = { _ in nil },
        @ViewBuilder content: @escaping (Events.Element) -> EventContent,
    ) {
        self.events = events
        placement = timePlacement
        self.status = status
        self.time = time
        self.content = content
    }

    // --- [ROWS]
    public var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(events.enumerated(), id: \.element.id) { offset, event in
                row(event, first: offset == 0, last: offset == events.count - 1)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func row(_ event: Events.Element, first: Bool, last: Bool) -> some View {
        let appearance = status(event).appearance
        let compact = controlSize == .small || controlSize == .mini
        let markSize: CGFloat = compact ? 15 : 20
        let inset: CGFloat = compact ? 4 : 6
        let spacing: CGFloat = 8
        let leadingTimeWidth: CGFloat? = if case .leading(let width) = placement { width } else { nil }
        let date = time(event)?.font(.caption).foregroundStyle(theme.colors.secondary)

        return HStack(alignment: .top, spacing: spacing) {
            if let width = leadingTimeWidth {
                date.frame(width: width, alignment: .trailing)
            }
            HStack(alignment: .top, spacing: spacing) {
                Image(systemName: appearance.symbol)
                    .font(.system(size: markSize))
                    .foregroundStyle(theme.colors[appearance.color])
                    .frame(width: markSize, height: markSize)
                    .accessibilityHidden(true)
                switch placement {
                    case .below:
                        VStack(alignment: .leading, spacing: 2) {
                            content(event)
                            date
                        }
                    case .inline:
                        HStack(alignment: .firstTextBaseline) {
                            content(event)
                            Spacer(minLength: 0)
                            date
                        }
                    case .leading:
                        content(event)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, inset)
        .background(alignment: .topLeading) {
            VStack(spacing: 0) {
                Rectangle().fill(theme.colors.border).frame(height: inset).opacity(first ? 0 : 1)
                Color.clear.frame(height: markSize)
                Rectangle().fill(theme.colors.border).opacity(last ? 0 : 1)
            }
            .frame(width: pixelLength)
            .frame(width: markSize)
            .padding(.leading, leadingTimeWidth.map { $0 + spacing } ?? 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(appearance.label))
    }
}
