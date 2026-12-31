public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    let axis: Axis
    let spacing: CGFloat?
    let outline: DirectionalShape
    let isInteractive: Bool?

    @Environment(\.buttonMetrics) private var metrics

    @Namespace private var cluster

    public func makeBody(configuration: Configuration) -> some View {
        let gap = spacing ?? metrics.padding.height
        let layout = AnyLayout(along: axis, spacing: gap)

        GlassEffectContainer(spacing: gap) {
            layout {
                ForEach(subviews: configuration.content) { subview in
                    subview.buttonStyle(.plain).padding(.horizontal, metrics.padding.width).padding(.vertical, metrics.padding.height).surface(.control(isInteractive: isInteractive), in: outline)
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
