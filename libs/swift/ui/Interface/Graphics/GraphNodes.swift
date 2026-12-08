public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public nonisolated enum GraphNodeState: Sendable {
    case normal
    case current
    case selected
    case inSelection

    fileprivate var label: Text? {
        switch self {
            case .normal: nil
            case .current: Text(.current)
            case .selected: Text("Selected", bundle: .module)
            case .inSelection: Text("In Selection", bundle: .module)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphNode: View {
    @Environment(\.self) private var environment
    private let title: Text
    private let detail: Text?
    private let badge: Text?
    private let symbol: SymbolSource?
    private let state: GraphNodeState
    private let tag: (color: Color, label: Text)?
    private let action: (() -> Void)?

    public init(
        _ title: Text,
        detail: Text? = nil,
        badge: Text? = nil,
        symbol: SymbolSource? = nil,
        state: GraphNodeState = .normal,
        tag: (color: Color, label: Text)? = nil,
        action: (() -> Void)? = nil,
    ) {
        self.title = title
        self.detail = detail
        self.badge = badge
        self.symbol = symbol
        self.state = state
        self.tag = tag
        self.action = action
    }

    public var body: some View {
        let label = state.label
        Group {
            if let action {
                Button(action: action) { card }.buttonStyle(.plain)
            } else {
                card
            }
        }
        .accessibilityAddTraits(state == .selected || state == .inSelection ? .isSelected : [])
        .accessibilityValue(label ?? Text(verbatim: ""), isEnabled: label != nil)
    }

    private var card: some View {
        let palette = environment.interfaceTheme.colors
        let differentiate = environment.accessibilityDifferentiateWithoutColor
        let shape = RoundedRectangle(cornerRadius: 8)
        let surface = Color(palette.opaque(palette.surface, in: environment, over: palette.canvas))
        let (color, stroke): (Color, StrokeStyle) =
            switch state {
                case .normal: (palette.border, StrokeStyle(lineWidth: 1))
                case .current: (palette.accent, StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))
                case .selected: (palette.accent, StrokeStyle(lineWidth: 2))
                case .inSelection: (palette.accent, StrokeStyle(lineWidth: 2, dash: [4, 3]))
            }
        let outline = palette.foreground(color, on: surface, in: environment, for: .graphic)
        let secondary = palette.foreground(palette.secondary, on: surface, in: environment)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let symbol { Glyph(symbol, size: 14) }
                title.font(.caption.weight(.semibold)).lineLimit(1)
                if let badge {
                    Spacer(minLength: 4)
                    badge.font(.caption2.monospacedDigit()).foregroundStyle(secondary)
                }
            }
            if let detail {
                detail.font(.caption.monospaced()).foregroundStyle(secondary).lineLimit(1).truncationMode(.middle)
            }
            if let tag, differentiate {
                tag.label.font(.caption2).foregroundStyle(secondary).lineLimit(1)
            }
        }
        .foregroundStyle(palette.foreground(palette.primary, on: surface, in: environment))
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(surface, in: shape)
        .overlay(alignment: .leading) {
            if let tag {
                Rectangle().fill(palette.foreground(tag.color, on: surface, in: environment, for: .graphic))
                    .frame(width: 3)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(tag.label)
                    .accessibilityHidden(differentiate)
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(outline, style: stroke)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }
}

public struct GraphEdgeBadge: View {
    @Environment(\.self) private var environment
    private let title: Text
    private let label: Text
    private let color: Color
    private let isSelected: Bool
    private let action: (() -> Void)?

    public init(_ title: Text, accessibilityLabel: Text, color: Color, isSelected: Bool = false, action: (() -> Void)? = nil) {
        self.title = title
        label = accessibilityLabel
        self.color = color
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Group {
            if let action { Button(action: action) { badge }.buttonStyle(.plain) } else { badge }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var badge: some View {
        let palette = environment.interfaceTheme.colors
        let surface = Color(palette.opaque(palette.raisedSurface, in: environment, over: palette.canvas))
        let outline = palette.foreground(color, on: surface, in: environment, for: .graphic)
        return title.font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .foregroundStyle(palette.foreground(palette.primary, on: surface, in: environment))
            .background(surface, in: .capsule)
            .overlay {
                Capsule().strokeBorder(outline, lineWidth: isSelected ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}
