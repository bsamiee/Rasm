public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    let axis: Axis
    let spacing: CGFloat?
    let outline: DirectionalShape
    let isInteractive: Bool?

    @Environment(\.theme) private var theme

    @Namespace private var cluster

    public func makeBody(configuration: Configuration) -> some View {
        let gap = spacing ?? theme.spacing.xs + theme.spacing.xxs
        let layout = AnyLayout(along: axis, spacing: gap)

        GlassEffectContainer(spacing: gap) {
            layout {
                ForEach(subviews: configuration.content) { subview in
                    subview.buttonStyle(.plain).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(.control(isInteractive: isInteractive), in: outline)
                        .glassEffectUnion(id: cluster, namespace: cluster)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static func glassCluster(axis: Axis = .horizontal, spacing: CGFloat? = nil, in outline: some Shape = Capsule(), isInteractive: Bool? = nil) -> Self {
        Self(axis: axis, spacing: spacing, outline: DirectionalShape(outline), isInteractive: isInteractive)
    }
}
