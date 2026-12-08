public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct InterfaceMaterial: Sendable {
    // --- [BACKING]

    fileprivate enum Backing: Sendable {
        case glass(Glass)
        case material(Material)
        case opaque
    }

    fileprivate let backing: Backing
    private let fallback: InterfacePalette.Role

    private init(_ backing: Backing, fallback: InterfacePalette.Role) {
        self.backing = backing
        self.fallback = fallback
    }

    func opaqueFill(in environment: EnvironmentValues) -> Color? {
        switch (backing, environment.accessibilityReduceTransparency, environment.colorSchemeContrast) {
            case (.opaque, _, _), (_, true, _), (_, _, .increased):
                let palette = environment.interfaceTheme.colors
                return Color(palette.opaque(palette[fallback], in: environment))
            default:
                return nil
        }
    }

    // --- [SURFACES]

    public static let floating = floating(.regular)
    public static let control = control(glass: .regular.interactive())
    public static let track = track(.regularMaterial)
    public static let opaque = Self(.opaque, fallback: .surface)

    public static func floating(_ glass: Glass) -> Self {
        Self(.glass(glass), fallback: .raisedSurface)
    }

    public static func control(glass: Glass) -> Self {
        Self(.glass(glass), fallback: .surface)
    }

    public static func control(material: Material) -> Self {
        Self(.material(material), fallback: .surface)
    }

    public static func track(_ material: Material) -> Self {
        Self(.material(material), fallback: .canvas)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct InterfaceMaterialModifier<Outline: Shape>: ViewModifier {
    @Environment(\.self) private var environment

    let material: InterfaceMaterial?
    let outline: Outline
    var opaqueFill: Color?

    func body(content: Content) -> some View {
        let fill = opaqueFill ?? material?.opaqueFill(in: environment)
        let (glass, backgroundMaterial): (Glass, Material?) =
            switch (material?.backing, fill) {
                case (.glass(let effect), nil): (environment.isEnabled ? effect : effect.interactive(false), nil)
                case (.material(let effect), nil): (.identity, effect)
                default: (.identity, nil)
            }

        content
            .glassEffect(glass, in: outline)
            .transformEnvironment(\.backgroundMaterial) { current in
                if backgroundMaterial != nil || fill != nil {
                    current = backgroundMaterial
                }
            }
            .background {
                Group {
                    if let fill {
                        let theme = environment.interfaceTheme
                        let edge = theme.colors.foreground(theme.colors.border, on: fill, in: environment, for: .graphic)
                        outline.fill(fill)
                            .stroke(edge, lineWidth: theme.metrics.borderWidth(in: environment) * 2)
                            .clipShape(outline)
                    } else if let backgroundMaterial {
                        outline.fill(backgroundMaterial)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

extension View {
    public func interfaceMaterial(_ material: InterfaceMaterial, in outline: some Shape) -> some View {
        modifier(InterfaceMaterialModifier(material: material, outline: outline))
    }
}
