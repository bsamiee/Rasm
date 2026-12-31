internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PlaceholderMetrics: Hashable, Sendable {
    public var period: TimeInterval = 1.6
    public var bandWidth: CGFloat = 240
    public var highlight: AdaptiveColor = .init(.white.opacity(0.2))
}

private struct LoadingPlaceholder: ViewModifier {
    @Environment(\.theme.placeholder) private var metrics
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.motionPolicy) private var motionPolicy

    @State private var frame = CGRect.zero

    let isActive: Bool

    private var sweep: some View {
        let windowWidth = windowObserver?.frame.width ?? frame.maxX
        let start = layoutDirection == .rightToLeft ? windowWidth - frame.maxX : frame.minX
        let width = frame.width.positiveFinite
        return AmbientCycle(period: metrics.period) { phase in
            let center = (windowWidth + metrics.bandWidth) * phase - metrics.bandWidth / 2 - start
            width.map { width in
                LinearGradient(
                    stops: [.init(color: .clear, location: 0), .init(color: metrics.highlight.swiftUIColor, location: 0.5), .init(color: .clear, location: 1)],
                    startPoint: UnitPoint(x: (center - metrics.bandWidth / 2) / width, y: 0.5), endPoint: UnitPoint(x: (center + metrics.bandWidth / 2) / width, y: 0.5))
            }
        } still: {
            Color.clear
        }.onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .global)
        } action: { shown in
            frame = shown
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        content.redacted(reason: isActive ? .placeholder : []).disabled(isActive).accessibilityHidden(isActive).overlay { isActive && motionPolicy.permitsMotion ? sweep : nil }.background {
            isActive ? Color.clear.accessibilityElement(children: .ignore).accessibilityLabel(Text(.loading)).accessibilityAddTraits(.updatesFrequently) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func loadingPlaceholder(_ isActive: Bool = true) -> some View { modifier(LoadingPlaceholder(isActive: isActive)) } }
