internal import Color
internal import CoreGraphics
internal import Desktop
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct NotchIsland<Content: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var direction

    let behavior: NotchBehavior
    let overlays: OverlayController
    let transition: SurfaceTransitionConfiguration?
    let content: Content

    private var animation: Animation? {
        let resolved = SurfaceTransitionConfiguration.resolved(for: motionPolicy, scale: theme.motion, configuration: transition)
        let duration = behavior.stage == .closed ? resolved.closeDuration : resolved.openDuration
        return motionPolicy == .system && duration > 0 ? .timingCurve(resolved.curve, duration: duration) : nil
    }

    private var message: Overlay.Presentation? {
        overlays.presentations(in: .notch).first { presentation in
            switch (presentation.overlay.placement, presentation.phase.isLive) {
            case (.inline, true): true
            case (.inline, false), (.window, _), (.panel, _): false
            }
        }
    }

    var body: some View {
        let (scene, stage, message) = (behavior.scene, behavior.stage, self.message)
        let (origin, shape) = (scene.origin, scene.shape(in: stage))
        let frame = scene.frame(in: stage)
        let region = frame.below(origin)
        let outline = NotchOutline(region: region, shape: shape)
        let ground = AdaptiveColor(scene.style.compactFill)
        let radii = RectangleCornerRadii(bottomLeading: scene.style.bottomCornerRadius, bottomTrailing: scene.style.bottomCornerRadius)
        let isHidden = !behavior.envelope.isFiniteNonEmpty || (stage == .closed && behavior.hidesStrip)
        Group(subviews: content.environment(\.layoutDirection, direction).grounded(on: ground).containerCornerRadii(radii)) { parts in
            ZStack(alignment: .topLeading) {
                NotchShadow(scene: scene, shape: shape).frame(width: region.width, height: region.height).offset(x: region.minX, y: region.minY).opacity(stage == .closed ? 0 : 1)
                ForEach(NotchSlot.companions, id: \.self) { slot in companion(slot, parts, scene.frame(of: slot, in: stage, around: frame)?.below(origin)) }
                Color.clear.surface(.notch(isExpanded: stage == .open), in: shape).frame(width: region.width, height: region.height).offset(x: region.minX, y: region.minY)
                ZStack(alignment: .topLeading) {
                    ForEach([NotchSlot.leading, .trailing], id: \.self) { slot in part(slot, parts, scene, stage, top: region.minY, from: origin.x) }
                    openBody(parts, scene, stage, scene.frame(in: .open).below(origin))
                    message.map { message in peek(message, scene, stage, scene.frame(in: .peeking).below(origin)) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipShape(outline).contentShape(outline).gesture(
                    TapGesture().onEnded { behavior.click() }, isEnabled: stage != .open)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.opacity(isHidden ? 0 : 1).animation(animation, value: stage).animation(animation, value: region).offset(x: origin.x - behavior.envelope.minX, y: behavior.envelope.maxY - origin.y)
            .environment(\.layoutDirection, .leftToRight).onChange(of: message == nil) { _, isOver in (isOver ? behavior : nil)?.peek(nil) }
    }

    private func views(_ slot: NotchSlot, _ parts: SubviewsCollection) -> some View { ForEach(parts.filter { $0.containerValues.notchSlot == slot }) { $0 } }

    private func part(_ slot: NotchSlot, _ parts: SubviewsCollection, _ scene: NotchScene, _ stage: NotchStage, top: CGFloat, from minX: CGFloat) -> some View {
        let span = scene.span(of: slot)
        let limit = stage == .open && scene.isFolded ? span.width : nil
        return HStack(spacing: 0) { views(slot, parts) }.fixedSize(horizontal: limit == nil, vertical: true).onGeometryChange(for: CGSize.self, of: \.size) { size in
            (limit == nil ? behavior : nil)?.measure(size, of: slot)
        }.frame(width: limit, height: scene.barHeight).offset(x: span.minX - minX, y: top).opacity(stage == .open || !scene.isFolded ? 1 : 0)
    }

    private func openBody(_ parts: SubviewsCollection, _ scene: NotchScene, _ stage: NotchStage, _ frame: CGRect) -> some View {
        let inset = scene.flare
        let room = scene.openSize.map { _ in CGSize(width: max(0, frame.width - 2 * inset), height: max(0, frame.height - scene.barHeight - scene.spacing)) }
        return VStack(spacing: 0) { views(.body, parts) }.frame(width: room?.width, height: room?.height, alignment: .top).fixedSize().onGeometryChange(for: CGSize.self, of: \.size) { size in
            (room == nil ? behavior : nil)?.measure(size, of: .body)
        }.frame(width: max(0, frame.width - 2 * inset), alignment: .top).offset(x: frame.minX + inset, y: frame.minY + scene.barHeight + scene.spacing).opacity(stage == .open ? 1 : 0).disabled(
            stage != .open
        ).allowsHitTesting(stage == .open).accessibilityHidden(stage != .open)
    }

    private func peek(_ message: Overlay.Presentation, _ scene: NotchScene, _ stage: NotchStage, _ frame: CGRect) -> some View {
        InlineOverlay(message).environment(\.layoutDirection, direction).frame(maxWidth: scene.geometry.expandedSize.width).frame(maxHeight: scene.style.peekHeight, alignment: .top).fixedSize()
            .onGeometryChange(for: CGSize.self, of: \.size) { behavior.peek($0) }.id(message.id).frame(width: frame.width).offset(x: frame.minX, y: frame.minY + scene.barHeight).opacity(
                stage == .peeking ? 1 : 0
            ).allowsHitTesting(stage == .peeking).transition(.opacity)
    }

    private func companion(_ slot: NotchSlot, _ parts: SubviewsCollection, _ frame: CGRect?) -> some View {
        let height = behavior.scene.sizes[slot]?.height ?? 0
        return HStack(spacing: 0) { views(slot, parts) }.fixedSize().onGeometryChange(for: CGSize.self, of: \.size) { behavior.measure($0, of: slot) }.scaleEffect(
            height > 0 ? (frame?.height ?? height) / height : 1, anchor: .topLeading
        ).offset(x: frame?.minX ?? 0, y: frame?.minY ?? 0)
    }
}

private struct NotchShadow: View {
    @Environment(\.theme) private var theme

    let scene: NotchScene
    let shape: NotchIslandShape

    var body: some View {
        let shadow = scene.style.exteriorShadow
        let reach = shadow.radius * 3 + abs(shadow.yOffset)
        let isAttached = scene.geometry.hasHardwareNotch
        shape.fill(.black).shadow(color: theme.colors[shadow.role].swiftUIColor.opacity(shadow.opacity), radius: shadow.radius, x: shadow.xOffset, y: shadow.yOffset).mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: isAttached ? scene.barHeight : 0)
                Color.black
            }.padding([.horizontal, .bottom], -reach).padding(.top, isAttached ? 0 : -reach).overlay { shape.fill(.black).blendMode(.destinationOut) }.compositingGroup()
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct NotchOutline: Shape {
    var region: CGRect
    var shape: NotchIslandShape

    var animatableData: AnimatablePair<CGRect.AnimatableData, NotchIslandShape.AnimatableData> {
        get { AnimatablePair(region.animatableData, shape.animatableData) }
        set { (region.animatableData, shape.animatableData) = (newValue.first, newValue.second) }
    }

    func path(in _: CGRect) -> Path { shape.path(in: region) }
}

@Animatable @MemberwiseInit(.public) public struct NotchIslandShape: Shape, Equatable, Sendable {
    public var topCornerRadius: CGFloat = SurfaceStyle.Notch().concaveTopCornerRadius
    public var bottomCornerRadius: CGFloat = SurfaceStyle.Notch().bottomCornerRadius

    public func path(in rect: CGRect) -> Path {
        let bottomRadius = min(max(0, bottomCornerRadius), rect.height * 0.5, rect.width * 0.5)
        return switch topCornerRadius {
        case _ where !rect.isFiniteNonEmpty: Path()
        case ..<0: concaveNotchPath(in: rect, flareRadius: min(-topCornerRadius, rect.width * 0.25, rect.height * 0.5), bottomRadius: bottomRadius)
        default: convexIslandPath(in: rect, topRadius: min(topCornerRadius, rect.width * 0.5, rect.height * 0.5), bottomRadius: bottomRadius)
        }
    }

    private func concaveNotchPath(in rect: CGRect, flareRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        let wallLeft = rect.minX + flareRadius
        let wallRight = rect.maxX - flareRadius
        let floorRadius = min(bottomRadius, (wallRight - wallLeft) * 0.5)

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: wallLeft, y: rect.minY + flareRadius), control: CGPoint(x: wallLeft, y: rect.minY))
        path.addLine(to: CGPoint(x: wallLeft, y: rect.maxY - floorRadius))
        path.addQuadCurve(to: CGPoint(x: wallLeft + floorRadius, y: rect.maxY), control: CGPoint(x: wallLeft, y: rect.maxY))
        path.addLine(to: CGPoint(x: wallRight - floorRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: wallRight, y: rect.maxY - floorRadius), control: CGPoint(x: wallRight, y: rect.maxY))
        path.addLine(to: CGPoint(x: wallRight, y: rect.minY + flareRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: wallRight, y: rect.minY))
        path.closeSubpath()
        return path
    }

    private func convexIslandPath(in rect: CGRect, topRadius: CGFloat, bottomRadius: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + topRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + topRadius), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + topRadius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

public struct NotchFadeMask: View {
    public init() {}

    public var body: some View {
        LinearGradient(
            stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.72), .init(color: .black.opacity(0.65), location: 0.90), .init(color: .clear, location: 1)], startPoint: .top,
            endPoint: .bottom)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NotchIslandShape { public var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed } }

extension View { public func notchFadeMask() -> some View { mask { NotchFadeMask() } } }
