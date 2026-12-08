public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum ChipInteraction: Sendable {
    case display
    case remove(label: Text, action: @MainActor () -> Void)
    case select(Binding<Bool>)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Chip<Label: View>: View {
    public enum Treatment: Sendable {
        case filled
        case tinted
        case outlined
    }

    private let treatment: Treatment
    private let interaction: ChipInteraction
    private let tint: AnyShapeStyle
    private let label: Label

    public init(
        _ treatment: Treatment = .tinted,
        tint: Color? = nil,
        interaction: ChipInteraction = .display,
        @ViewBuilder label: () -> Label,
    ) {
        self.treatment = treatment
        self.tint = tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.tint)
        self.interaction = interaction
        self.label = label()
    }

    @ViewBuilder public var body: some View {
        switch interaction {
            case .display:
                decoration { label }
            case .remove(let removeLabel, let action):
                decoration {
                    HStack(spacing: 4) {
                        label
                        Button(action: action) {
                            Image(systemName: "xmark")
                                .imageScale(.small)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(removeLabel)
                    }
                }
            case .select(let selection):
                Toggle(isOn: selection) {
                    decoration(selected: selection.wrappedValue) {
                        HStack(spacing: 4) {
                            label
                            if selection.wrappedValue {
                                Image(systemName: "checkmark")
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                .toggleStyle(.button)
                .buttonStyle(.plain)
        }
    }

    private func decoration(
        selected: Bool = false,
        @ViewBuilder content: () -> some View,
    ) -> some View {
        let shape = Capsule()
        let opacity: (fill: Double, stroke: Double) =
            switch treatment {
                case .filled: (selected ? 0.34 : 0.24, 0)
                case .tinted: (selected ? 0.24 : 0.12, 0)
                case .outlined: (0, selected ? 1 : 0.5)
            }
        return content()
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(opacity.fill), in: shape)
            .overlay { shape.strokeBorder(tint.opacity(opacity.stroke)).allowsHitTesting(false) }
            .contentShape([.interaction, .focusEffect], shape)
    }
}
