internal import Appearance
internal import CoreGraphics
internal import Foundation
internal import Motion
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func surfaceEffect(
        _ effect: some SurfaceEffect,
        drivers: EffectDriver = [],
        isEnabled: Bool = true,
    ) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effect, drivers: drivers, isEnabled: isEnabled))
    }

    public func surfaceEffects(
        drivers: EffectDriver = [],
        isEnabled: Bool = true,
        @SurfaceEffectBuilder _ effects: () -> some SurfaceEffect,
    ) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effects(), drivers: drivers, isEnabled: isEnabled))
    }
}

extension VisualEffect {
    public func surfaceEffect(
        _ effect: some ColorSurfaceEffect,
        in proxy: GeometryProxy,
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        isEnabled: Bool = true,
    ) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        return self.colorEffect(effect.colorShader(in: proxy.size, context: context, budget: budget), isEnabled: active)
    }

    public func surfaceEffect(
        _ effect: some DistortionSurfaceEffect,
        in proxy: GeometryProxy,
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        isEnabled: Bool = true,
    ) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        let resolved = effect.distortionShader(in: proxy.size, context: context, budget: budget)
        return self.distortionEffect(resolved.shader, maxSampleOffset: resolved.maxSampleOffset, isEnabled: active)
    }

    public func surfaceEffect(
        _ effect: some LayerSurfaceEffect,
        in proxy: GeometryProxy,
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        isEnabled: Bool = true,
    ) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        let resolved = effect.layerShader(in: proxy.size, context: context, budget: budget)
        return self.layerEffect(resolved.shader, maxSampleOffset: resolved.maxSampleOffset, isEnabled: active)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceEffectHostModifier<Effect: SurfaceEffect>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel

    @State private var localChannel: SurfaceInteractionChannel?
    @State private var surfaceSize: CGSize = .zero
    @State private var accumulatedTime: TimeInterval = 0
    @State private var resumeDate: Date?

    let effect: Effect
    let drivers: EffectDriver
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let budget = EffectBudget.resolve(renderActivity: renderActivity, motionPolicy: motionPolicy)
        let needsClock = effect.requiresClock || drivers.contains(.clock)
        let clockRunning = isEnabled && needsClock && motionPolicy.permitsAmbientMotion && !budget.isPaused && budget.permitsShaders
        let needsLocalChannel = inheritedChannel == nil && (drivers.contains(.hover) || drivers.contains(.drag))
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && reduceTransparency)
        let frameInterval: TimeInterval? =
            switch (budget.frameInterval, renderActivity.frameInterval) {
                case (let lhs?, let rhs?): max(lhs, rhs)
                case (let value?, nil), (nil, let value?): value
                case (nil, nil): nil
            }

        rendered(content: content, active: active, budget: budget, needsClock: needsClock, clockRunning: clockRunning, frameInterval: frameInterval)
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                surfaceSize = newSize
            }
            .onContinuousHover(coordinateSpace: .local) { phase in
                guard needsLocalChannel, drivers.contains(.hover), surfaceSize.width > 0, surfaceSize.height > 0 else { return }
                let channel = ensureLocalChannel()
                switch phase {
                    case .active(let location):
                        let normalized = CGPoint(x: location.x / surfaceSize.width, y: location.y / surfaceSize.height)
                        channel.update(SurfaceInteraction(phase: .hovered, normalizedLocation: normalized, velocity: .zero))
                    case .ended:
                        channel.reset()
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        guard needsLocalChannel, drivers.contains(.drag), surfaceSize.width > 0, surfaceSize.height > 0 else { return }
                        let channel = ensureLocalChannel()
                        let normalized = CGPoint(x: value.location.x / surfaceSize.width, y: value.location.y / surfaceSize.height)
                        let velocity = CGVector(dx: value.velocity.width, dy: value.velocity.height)
                        channel.update(SurfaceInteraction(phase: .dragging, normalizedLocation: normalized, velocity: velocity))
                    }
                    .onEnded { _ in
                        guard needsLocalChannel, drivers.contains(.drag) else { return }
                        localChannel?.reset()
                    },
                isEnabled: needsLocalChannel && drivers.contains(.drag),
            )
            .onChange(of: clockRunning, initial: true) { _, running in
                switch (running, resumeDate) {
                    case (true, nil):
                        resumeDate = Date()
                    case (false, let started?):
                        accumulatedTime += max(0, Date().timeIntervalSince(started))
                        resumeDate = nil
                    case (true, .some), (false, nil):
                        break
                }
            }
    }

    @ViewBuilder
    private func rendered(
        content: Content,
        active: Bool,
        budget: EffectBudget,
        needsClock: Bool,
        clockRunning: Bool,
        frameInterval: TimeInterval?,
    ) -> some View {
        if needsClock {
            TimelineView(.animation(minimumInterval: frameInterval, paused: !clockRunning)) { timeline in
                let delta = clockRunning ? resumeDate.map { started in max(0, timeline.date.timeIntervalSince(started)) } ?? 0 : 0
                applied(content: content, active: active, budget: budget, time: accumulatedTime + delta)
            }
        } else {
            applied(content: content, active: active, budget: budget, time: accumulatedTime)
        }
    }

    @ViewBuilder
    private func applied(content: Content, active: Bool, budget: EffectBudget, time: Double) -> some View {
        if active {
            let resolvedTheme = theme.uniforms(colorScheme: colorScheme, contrast: colorSchemeContrast, pixelLength: pixelLength)
            let context = EffectContext(
                interaction: (inheritedChannel ?? localChannel)?.current ?? .idle,
                time: time,
                theme: resolvedTheme,
                colorScheme: colorScheme,
                contrast: colorSchemeContrast,
                pixelLength: pixelLength,
                reduceTransparency: reduceTransparency,
                isRTL: layoutDirection == .rightToLeft,
            )
            content.modifier(effect.makeModifier(size: surfaceSize, context: context, budget: budget))
        } else {
            content
        }
    }

    private func ensureLocalChannel() -> SurfaceInteractionChannel {
        if let localChannel { return localChannel }
        let created = SurfaceInteractionChannel()
        localChannel = created
        return created
    }
}
