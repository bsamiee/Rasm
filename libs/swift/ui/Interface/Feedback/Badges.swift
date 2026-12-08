import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct StatusBadge: View {
    // --- [CONTENT]

    public enum Value: Sendable {
        case count(Int, label: Text, limit: Int = 99)
        case label(Text, systemImage: String? = nil)
        case dot(Text, systemImage: String? = nil)
    }

    private let value: Value
    private let role: InterfacePalette.Role
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo: .caption) private var dotDiameter = 7.0

    public init(_ value: Value, role: InterfacePalette.Role = .accent) {
        self.value = value
        self.role = role
    }

    // --- [PRESENTATION]

    public var body: some View {
        switch value {
            case .count(let count, let label, let limit):
                let cappedCount = max(0, limit)
                let uncapped = Text(count, format: .number)
                let display = count > cappedCount ? Text("\(Text(cappedCount, format: .number))+", bundle: .module) : uncapped
                capsule(display.monospacedDigit())
                    .accessibilityLabel(label)
                    .accessibilityValue(uncapped)
            case .label(let text, let systemImage):
                capsule(text, systemImage: systemImage)
            case .dot(let label, let systemImage):
                if differentiateWithoutColor {
                    capsule(label, systemImage: systemImage)
                } else {
                    Group {
                        if let systemImage {
                            Image(systemName: systemImage)
                        } else {
                            Circle().frame(width: dotDiameter, height: dotDiameter)
                        }
                    }
                    .foregroundStyle(theme.colors[role])
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(.isStaticText)
                }
        }
    }

    private func capsule(_ text: Text, systemImage: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            text
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.primary)
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background(theme.colors[role].opacity(0.15), in: .capsule)
        .accessibilityElement(children: .combine)
    }
}
