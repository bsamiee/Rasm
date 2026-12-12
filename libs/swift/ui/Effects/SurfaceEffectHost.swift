internal import Appearance
internal import CoreGraphics
internal import Foundation
internal import Motion
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func surfaceEffect(drivers: EffectDriver = [], isEnabled: Bool = true, @SurfaceEffectBuilder _ effect: () -> some SurfaceEffect) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effect(), drivers: drivers, isEnabled: isEnabled))
    }
}

extension VisualEffect {
    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        let (shader, offset, usage): (Shader, CGSize, Shader.UsageType) =
            switch effect.inlinePass(in: proxy.size, context: context, budget: budget) {
            case .color(let shader): (shader, .zero, .colorEffect)
            case .distortion(let shader, let offset): (shader, offset, .distortionEffect)
            case .layer(let shader, let offset): (shader, offset, .layerEffect)
            }
        return colorEffect(shader, isEnabled: active && usage == .colorEffect).distortionEffect(shader, maxSampleOffset: offset, isEnabled: active && usage == .distortionEffect).layerEffect(
            shader, maxSampleOffset: offset, isEnabled: active && usage == .layerEffect)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceEffectHostModifier<Effect: SurfaceEffect>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel

    @State private var surfaceSize = CGSize.zero
    @State private var hover = SurfaceInteraction.idle
    @State private var elapsed: TimeInterval = 0
    @State private var resumed: Date?
    @GestureState private var drag: SurfaceInteraction? = nil

    let effect: Effect
    let drivers: EffectDriver
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let permitted = isEnabled && !(effect.degradesOnReduceTransparency && reduceTransparency)
        let budget = permitted ? EffectBudget.resolve(renderActivity: renderActivity, motionPolicy: motionPolicy) : .minimal
        let clockRunning = (effect.requiresClock || drivers.contains(.clock)) && motionPolicy.permitsAmbientMotion && !budget.isPaused
        let uniforms = theme.uniforms(colorScheme: colorScheme, contrast: contrast, pixelLength: pixelLength)

        TimelineView(.animation(minimumInterval: [budget.frameInterval, renderActivity.frameInterval].compactMap(\.self).max(), paused: !clockRunning)) { timeline in
            let context = EffectContext(
                interaction: inheritedChannel?.current ?? drag ?? (drivers.contains(.hover) ? hover : .idle), time: time(at: timeline.date), theme: uniforms, colorScheme: colorScheme,
                contrast: contrast, pixelLength: pixelLength, reduceTransparency: reduceTransparency, isRTL: layoutDirection == .rightToLeft)
            content.modifier(effect.makeModifier(size: surfaceSize, context: context, budget: budget))
        }.onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            surfaceSize = size
        }.onContinuousHover(coordinateSpace: .local) { phase in
            hover =
                switch phase {
                case .active(let location): SurfaceInteraction(phase: .hovered, normalizedLocation: normalized(location))
                case .ended: .idle
                }
        }.simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local).updating($drag) { value, interaction, _ in
                interaction = SurfaceInteraction(
                    phase: .dragging, normalizedLocation: normalized(value.location), velocity: CGVector(dx: value.velocity.width, dy: value.velocity.height))
            }, isEnabled: inheritedChannel == nil && drivers.contains(.drag)
        ).onChange(of: clockRunning, initial: true) { _, running in
            let now = Date()
            elapsed = time(at: now)
            resumed = running ? now : nil
        }
    }

    private func normalized(_ location: CGPoint) -> CGPoint { CGPoint(x: location.x / surfaceSize.width, y: location.y / surfaceSize.height) }

    private func time(at date: Date) -> TimeInterval { elapsed + (resumed.map { started in max(0, date.timeIntervalSince(started)) } ?? 0) }
}
