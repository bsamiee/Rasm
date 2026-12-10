public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct NotchIslandShape: Shape, Sendable {
    public var topCornerRadius: CGFloat
    public var bottomCornerRadius: CGFloat

    public var animatableData: AnimatableValues<CGFloat, CGFloat> {
        get { AnimatableValues(topCornerRadius, bottomCornerRadius) }
        set { (topCornerRadius, bottomCornerRadius) = newValue.value }
    }

    public init(topCornerRadius: CGFloat = -12, bottomCornerRadius: CGFloat = 18) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }

    public func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        let bottomRadius = min(max(0, bottomCornerRadius), rect.height * 0.5, rect.width * 0.5)
        return if topCornerRadius < 0 {
            concaveNotchPath(in: rect, flareRadius: min(-topCornerRadius, rect.width * 0.25, rect.height * 0.5), bottomRadius: bottomRadius)
        } else {
            convexIslandPath(in: rect, topRadius: min(topCornerRadius, rect.width * 0.5, rect.height * 0.5), bottomRadius: bottomRadius)
        }
    }

    private func concaveNotchPath(in rect: CGRect, flareRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        let wallLeft = rect.minX + flareRadius
        let wallRight = rect.maxX - flareRadius

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: wallLeft, y: rect.minY + flareRadius),
            control: CGPoint(x: wallLeft, y: rect.minY),
        )
        path.addLine(to: CGPoint(x: wallLeft, y: rect.maxY - bottomRadius))
        path.addQuadCurve(
            to: CGPoint(x: wallLeft + bottomRadius, y: rect.maxY),
            control: CGPoint(x: wallLeft, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: wallRight - bottomRadius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: wallRight, y: rect.maxY - bottomRadius),
            control: CGPoint(x: wallRight, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: wallRight, y: rect.minY + flareRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: wallRight, y: rect.minY),
        )
        path.closeSubpath()
        return path
    }

    private func convexIslandPath(in rect: CGRect, topRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + topRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + topRadius),
            control: CGPoint(x: rect.maxX, y: rect.minY),
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius),
            control: CGPoint(x: rect.minX, y: rect.maxY),
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + topRadius, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY),
        )
        path.closeSubpath()
        return path
    }
}

public enum NotchCompanionSlot: Hashable, Sendable {
    case leading
    case trailing
    case body
}

public struct NotchCompanionLayerLayout: Layout, Sendable {
    public let notchWidth: CGFloat
    public let barHeight: CGFloat
    public let spacing: CGFloat

    public init(notchWidth: CGFloat, barHeight: CGFloat, spacing: CGFloat = 8) {
        self.notchWidth = max(0, notchWidth)
        self.barHeight = max(0, barHeight)
        self.spacing = max(0, spacing)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width =
            proposal.width
            ?? max(
                notchWidth,
                subviews.map { view in view.sizeThatFits(.unspecified).width }.max() ?? 0,
            )
        let bodyHeight =
            subviews
            .filter { view in view[NotchSlotKey.self] == .body }
            .map { view in view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
            .max() ?? 0
        return CGSize(width: width, height: barHeight + (bodyHeight > 0 ? spacing + bodyHeight : 0))
    }

    public func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let wingWidth = max(0, (bounds.width - notchWidth) * 0.5 - spacing)
        for subview in subviews {
            switch subview[NotchSlotKey.self] {
                case .leading:
                    subview.place(
                        at: CGPoint(x: bounds.minX + wingWidth * 0.5, y: bounds.minY + barHeight * 0.5),
                        anchor: .center,
                        proposal: ProposedViewSize(width: wingWidth, height: barHeight),
                    )
                case .trailing:
                    subview.place(
                        at: CGPoint(x: bounds.maxX - wingWidth * 0.5, y: bounds.minY + barHeight * 0.5),
                        anchor: .center,
                        proposal: ProposedViewSize(width: wingWidth, height: barHeight),
                    )
                case .body:
                    subview.place(
                        at: CGPoint(x: bounds.midX, y: bounds.minY + barHeight + spacing),
                        anchor: .top,
                        proposal: ProposedViewSize(width: bounds.width, height: max(0, bounds.height - barHeight - spacing)),
                    )
            }
        }
    }
}

private struct NotchSlotKey: LayoutValueKey {
    static let defaultValue: NotchCompanionSlot = .body
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct NotchFadeMask: View {
    public init() {}

    public var body: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.72),
                .init(color: .black.opacity(0.65), location: 0.90),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom,
        )
    }
}

public struct NotchExteriorShadowModifier: ViewModifier {
    private let shape: NotchIslandShape
    private let radius: CGFloat
    private let color: Color

    public init(shape: NotchIslandShape, radius: CGFloat, isVisible: Bool, color: Color = .black.opacity(0.45)) {
        self.shape = shape
        self.radius = isVisible ? radius : 0
        self.color = color
    }

    public func body(content: Content) -> some View {
        content.background {
            if radius > 0 {
                shape
                    .fill(color)
                    .shadow(color: color, radius: radius, y: 4)
                    .overlay {
                        shape.blendMode(.destinationOut)
                    }
                    .compositingGroup()
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    public func notchSlot(_ slot: NotchCompanionSlot) -> some View {
        layoutValue(key: NotchSlotKey.self, value: slot)
    }

    public func notchFadeMask() -> some View {
        mask(NotchFadeMask())
    }

    public func notchExteriorShadow(
        shape: NotchIslandShape,
        radius: CGFloat = 14,
        color: Color = .black.opacity(0.45),
        isVisible: Bool = true,
    ) -> some View {
        modifier(NotchExteriorShadowModifier(shape: shape, radius: radius, isVisible: isVisible, color: color))
    }
}
