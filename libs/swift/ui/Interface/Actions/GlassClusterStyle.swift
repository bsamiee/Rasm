internal import Appearance
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GlassClusterShape: Hashable, CaseIterable, Sendable {
    case capsule
    case rounded
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static var glassCluster: Self { Self() }

    public static func glassCluster(
        axis: Axis = .horizontal,
        spacing: CGFloat = 6,
        shape: GlassClusterShape = .capsule,
        isInteractive: Bool = true,
    ) -> Self {
        Self(axis: axis, spacing: spacing, shape: shape, isInteractive: isInteractive)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    private let axis: Axis
    private let spacing: CGFloat
    private let shape: GlassClusterShape
    private let isInteractive: Bool

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Namespace private var clusterNamespace

    public init(
        axis: Axis = .horizontal,
        spacing: CGFloat = 6,
        shape: GlassClusterShape = .capsule,
        isInteractive: Bool = true,
    ) {
        self.axis = axis
        self.spacing = spacing.isFinite ? max(0, spacing) : 6
        self.shape = shape
        self.isInteractive = isInteractive
    }

    public func makeBody(configuration: Configuration) -> some View {
        let radius: CGFloat =
            switch shape {
                case .capsule: theme.radii.pill
                case .rounded: theme.radii.control
            }
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let stack =
            switch axis {
                case .horizontal: AnyLayout(HStackLayout(spacing: spacing))
                case .vertical: AnyLayout(VStackLayout(spacing: spacing))
            }

        GlassEffectContainer(spacing: spacing) {
            Group(subviews: configuration.content) { subviews in
                stack {
                    ForEach(subviews) { subview in
                        subview
                            .buttonStyle(.plain)
                            .padding(.horizontal, theme.spacing.sm)
                            .padding(.vertical, theme.spacing.xs)
                            .glassEffect(.regular.interactive(isEnabled && isInteractive), in: outline)
                            .glassEffectUnion(id: "glass-cluster", namespace: clusterNamespace)
                            .contentShape([.interaction, .focusEffect], outline)
                    }
                }
            }
        }
    }
}
