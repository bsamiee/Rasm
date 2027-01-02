internal import Color
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PlaceholderMetrics: Hashable, Sendable {
    public var period: TimeInterval = 1.6
    public var bandWidth: CGFloat = 240
    public var highlight: AdaptiveColor? = nil
}

private struct LoadingPlaceholder: ViewModifier {
    @Environment(\.theme.placeholder) private var metrics
    @Environment(\.theme.colors) private var colors
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.motionPolicy) private var motionPolicy

    @State private var frame = CGRect.zero

    let isActive: Bool
    let label: Text?

    private var sweep: some View {
        let windowWidth = windowObserver?.frame.width ?? frame.maxX
        return Group {
            switch (frame.width.positiveFinite, metrics.bandWidth.positiveFinite, windowWidth.positiveFinite) {
            case (let width?, let band?, let span?) where !frame.isEmpty:
                let start = layoutDirection == .rightToLeft ? span - frame.maxX : frame.minX
                let highlight = (metrics.highlight ?? colors[.highlight]).swiftUIColor
                AmbientCycle(period: metrics.period) { phase in
                    let leading = (span + band) * phase - band - start
                    LinearGradient(colors: [.clear, highlight, .clear], startPoint: UnitPoint(x: leading / width, y: 0.5), endPoint: UnitPoint(x: (leading + band) / width, y: 0.5))
                } still: {
                    SwiftUI.Color.clear
                }
            case (_, _, _): SwiftUI.Color.clear
            }
        }.onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .global)
        } action: { shown in
            frame = shown
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        content.redacted(reason: isActive ? .placeholder : []).disabled(isActive).accessibilityHidden(true, isEnabled: isActive).overlay { isActive && motionPolicy.permitsMotion ? sweep : nil }
            .background { isActive ? SwiftUI.Color.clear.accessibilityElement(children: .ignore).accessibilityLabel(label ?? Text(.loading)).accessibilityAddTraits(.updatesFrequently) : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func loadingPlaceholder(_ isActive: Bool = true, label: Text? = nil) -> some View { modifier(LoadingPlaceholder(isActive: isActive, label: label)) } }
