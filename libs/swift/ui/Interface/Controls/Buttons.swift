public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct BusyButton<Label: View>: View {
    private let isBusy: Bool
    private let role: ButtonRole?
    private let action: @MainActor () -> Void
    private let label: Label

    public init(
        isBusy: Bool,
        role: ButtonRole? = nil,
        action: @escaping @MainActor () -> Void,
        @ViewBuilder label: () -> Label,
    ) {
        self.isBusy = isBusy
        self.role = role
        self.action = action
        self.label = label()
    }

    public var body: some View {
        Button(role: role, action: action) {
            label
                .opacity(isBusy ? 0 : 1)
                .overlay {
                    if isBusy {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityRepresentation { label }
        }
        .disabled(isBusy)
        .accessibilityValue(Text("In progress", bundle: .module), isEnabled: isBusy)
    }
}

public struct SurfaceButtonStyle: ButtonStyle {
    public enum Treatment: Sendable {
        case filled
        case tinted
        case outlined
        case quiet
    }

    private let treatment: Treatment
    private let tint: Color?
    private let hoverHighlight: Color?

    public init(_ treatment: Treatment = .tinted, tint: Color? = nil, hoverHighlight: Color? = .primary.opacity(0.08)) {
        self.treatment = treatment
        self.tint = tint
        self.hoverHighlight = hoverHighlight
    }

    public func makeBody(configuration: Configuration) -> some View {
        SurfaceButtonLabel(configuration: configuration, treatment: treatment, tint: tint, hoverHighlight: hoverHighlight)
    }
}

private struct SurfaceButtonLabel: View {
    let configuration: ButtonStyle.Configuration
    let treatment: SurfaceButtonStyle.Treatment
    let tint: Color?
    let hoverHighlight: Color?

    @Environment(\.self) private var environment
    @State private var isHovered = false

    var body: some View {
        let bounds = Capsule()
        let theme = environment.interfaceTheme
        let palette = theme.colors
        let destructive = configuration.role == .destructive ? palette[.destructive] : nil
        let accent = (destructive ?? tint).map(AnyShapeStyle.init) ?? AnyShapeStyle(.tint)
        let paint: (material: InterfaceMaterial?, tintStrength: Double?, outlined: Bool) =
            switch treatment {
                case .filled: (.control(material: .thickMaterial), 0.28, false)
                case .tinted: (.control(material: .thinMaterial), 0.14, false)
                case .outlined: (nil, nil, true)
                case .quiet: (nil, nil, false)
            }
        let opaqueFill = paint.material?.opaqueFill(in: environment)
        let usesBoundaryFeedback =
            environment.accessibilityDifferentiateWithoutColor || environment.accessibilityShowBorders
            || environment.accessibilityReduceTransparency || environment.colorSchemeContrast == .increased
        let highlight: Color? =
            switch (environment.isEnabled, configuration.isPressed, isHovered) {
                case (true, true, _): Color.primary.opacity(0.15)
                case (true, false, true): hoverHighlight
                default: nil
            }
        let restingBorder = paint.outlined || environment.accessibilityShowBorders || opaqueFill != nil ? 1 : 0
        let prominenceBorder = environment.isEnabled && usesBoundaryFeedback && treatment == .filled ? 1 : 0
        let interactionBorder = usesBoundaryFeedback && highlight != nil ? (configuration.isPressed ? 2 : 1) : 0
        let borderWeight = restingBorder + prominenceBorder + interactionBorder
        let foreground: AnyShapeStyle
        if !environment.isEnabled {
            foreground = AnyShapeStyle(palette[.disabled])
        } else if let opaqueFill {
            foreground = AnyShapeStyle(palette.foreground(destructive ?? palette.primary, on: opaqueFill, in: environment))
        } else {
            foreground = AnyShapeStyle(.foreground)
        }
        let padding: (horizontal: CGFloat, vertical: CGFloat) =
            switch environment.controlSize {
                case .mini: (7, 3)
                case .small: (9, 4)
                case .regular: (12, 5)
                default: (16, 7)
            }

        return configuration.label
            .foregroundStyle(foreground)
            .padding(.horizontal, padding.horizontal)
            .padding(.vertical, padding.vertical)
            .background {
                ZStack {
                    if let strength = paint.tintStrength, opaqueFill == nil, environment.isEnabled {
                        bounds.fill(accent.opacity(strength))
                    }
                    if let highlight, !usesBoundaryFeedback {
                        bounds.fill(highlight)
                    }
                    if borderWeight > (opaqueFill == nil ? 0 : 1) {
                        let border =
                            if let ground = opaqueFill {
                                AnyShapeStyle(palette.foreground(palette.border, on: ground, in: environment, for: .graphic))
                            } else if !environment.isEnabled || usesBoundaryFeedback {
                                AnyShapeStyle(.foreground)
                            } else {
                                AnyShapeStyle(accent.opacity(0.65))
                            }
                        bounds.strokeBorder(border, lineWidth: theme.metrics.borderWidth(in: environment) * CGFloat(borderWeight))
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .modifier(InterfaceMaterialModifier(material: paint.material, outline: bounds, opaqueFill: opaqueFill))
            .contentShape([.interaction, .focusEffect], bounds)
            .onAdmittedHover { isHovered = $0 }
            .motionAnimation(.smooth(duration: 0.14), value: highlight)
    }
}

public struct ActionGroup<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        Group(subviews: content) { actions in
            if let first = actions.first {
                HStack(spacing: 2) {
                    ForEach(actions) { action in
                        if action.id != first.id {
                            Divider()
                                .frame(height: 14)
                                .accessibilityHidden(true)
                        }
                        action
                    }
                }
                .buttonStyle(SurfaceButtonStyle(.quiet))
                .padding(3)
                .interfaceMaterial(.floating, in: Capsule())
                .accessibilityElement(children: .contain)
            }
        }
    }
}
