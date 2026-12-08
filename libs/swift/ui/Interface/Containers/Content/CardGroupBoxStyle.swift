public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct CardGroupBoxStyle: GroupBoxStyle {
    // --- [STYLE]

    public enum Surface: Sendable {
        case filled
        case outlined
        case glass
    }

    private let surface: Surface
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.self) private var environment

    public init(_ surface: Surface = .filled) {
        self.surface = surface
    }

    public func makeBody(configuration: Configuration) -> some View {
        let shape = theme.metrics.surfaceShape
        let palette = theme.colors
        let material = InterfaceMaterial.floating
        let glassFill = surface == .glass ? material.opaqueFill(in: environment) : nil
        let fill: Color.Resolved? =
            switch surface {
                case .filled: palette.surface.resolve(in: environment)
                case .outlined: nil
                case .glass: glassFill?.resolve(in: environment)
            }
        let foreground =
            if let fill, fill.opacity >= 1 {
                AnyShapeStyle(palette.foreground(palette.primary, onOpaque: fill, in: environment))
            } else {
                AnyShapeStyle(.foreground)
            }

        return VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
            configuration.label.font(theme.typography.heading)
            configuration.content
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.all, theme.metrics.contentPadding)
        .background {
            switch surface {
                case .filled, .outlined:
                    if let fill { shape.fill(fill) }
                case .glass:
                    shape.fill(.clear)
                        .modifier(InterfaceMaterialModifier(material: material, outline: shape, opaqueFill: glassFill))
            }
        }
        .overlay {
            if case .outlined = surface {
                shape
                    .stroke(theme.colors.border, lineWidth: theme.metrics.borderWidth(in: environment) * 2)
                    .clipShape(shape)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
