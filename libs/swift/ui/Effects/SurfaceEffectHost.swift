internal import Interface
internal import CoreGraphics
internal import Foundation
internal import QuartzCore
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func surfaceEffect(_ effect: some SurfaceEffect, drivers: EffectDriver = [], isEnabled: Bool = true) -> some View {
        modifier(SurfaceEffectHostModifier(effect: EffectChain.buildExpression(effect), drivers: drivers, isEnabled: isEnabled))
    }

    public func surfaceEffect(drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: () -> EffectChain) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effect(), drivers: drivers, isEnabled: isEnabled))
    }

    public func surfaceEffectBackground(drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effects: () -> EffectChain) -> some View {
        surfaceEffectBackground(drivers: drivers, isEnabled: isEnabled, source: { Color.clear }, effects)
    }

    public func surfaceEffectBackground<Source: View>(drivers: EffectDriver = [], isEnabled: Bool = true, @ViewBuilder source: () -> Source, @EffectChain _ effects: () -> EffectChain) -> some View {
        let chain = effects()
        let backdrop = source()
        return background { backdrop.surfaceEffect(chain, drivers: drivers, isEnabled: isEnabled).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

extension VisualEffect {
    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        return applying(active ? effect.inlinePass(in: proxy.size, context: context, budget: budget) : .disabled, isEnabled: active)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceEffectHostModifier: ViewModifier {
    @Environment(\.self) private var environment

    @State private var surfaceSize = CGSize.zero
    @State private var hover = SurfaceInteraction.idle
    @State private var elapsed: TimeInterval = 0
    @State private var resumed: TimeInterval?
    @State private var lastBoundary: TimeInterval = 0
    @GestureState private var drag: SurfaceInteraction?

    let effect: EffectChain
    let drivers: EffectDriver
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let renderActivity = environment.renderActivity
        let motionPolicy = environment.motionPolicy
        let inheritedChannel = environment.surfaceInteractionChannel
        let budget = EffectPowerState.shared.budget(for: renderActivity, motion: motionPolicy)
        let requested = effect.drivers(reducesTransparency: environment.accessibilityReduceTransparency).union(drivers)
        let active = isEnabled && budget.permitsShaders
        let motionAllowed = active && motionPolicy.permitsAmbientMotion && !budget.isPaused
        let now = max(CACurrentMediaTime(), lastBoundary)
        let elapsed = time(at: now)
        let windows = drivers.contains(.clock) ? nil : effect.animationWindows(in: surfaceSize, budget: budget, reducesTransparency: environment.accessibilityReduceTransparency)
        let clockRunning = motionAllowed && requested.contains(.clock) && (windows.map { $0.contains { $0.contains(elapsed) } } ?? true)
        let nextBoundary = windows?.lazy.compactMap { interval -> Double? in
            switch elapsed {
            case ..<interval.lowerBound: interval.lowerBound
            case interval: interval.upperBound
            default: nil
            }
        }.min()
        let wakeup = motionAllowed ? resumed.flatMap { start in nextBoundary.map { start + $0 - self.elapsed } } : nil
        let tracksHover = active && inheritedChannel == nil && requested.contains(.hover)
        let tracksDrag = active && inheritedChannel == nil && requested.contains(.drag)
        let colors = EffectContext(environment: environment, authoredColors: effect.authoredColors)

        TimelineView(.animation(minimumInterval: [budget.frameInterval, renderActivity.frameInterval].compactMap(\.self).max(), paused: !clockRunning)) { _ in
            let context = colors.withTime(time(at: max(CACurrentMediaTime(), lastBoundary)), interaction: inheritedChannel?.current ?? (tracksDrag ? drag : nil) ?? (tracksHover ? hover : .idle))
            content.modifier(EffectPassModifier(passes: effect.resolvedPasses(context: context, budget: budget), isEnabled: active))
        }.onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            surfaceSize = size
        }.onContinuousHover(coordinateSpace: .local) { phase in
            switch (tracksHover, phase) {
            case (true, .active(let location)): hover = SurfaceInteraction(phase: .hovered, normalizedLocation: normalized(location))
            case (true, .ended): hover = .idle
            case (false, _): break
            }
        }.simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local).updating($drag) { value, interaction, _ in
                interaction = SurfaceInteraction(phase: .dragging, normalizedLocation: normalized(value.location), velocity: CGVector(dx: value.velocity.width, dy: value.velocity.height))
            }, isEnabled: tracksDrag
        ).onChange(of: motionAllowed, initial: true) { _, running in
            let now = CACurrentMediaTime()
            self.elapsed = time(at: now)
            resumed = running ? now : nil
        }.task(id: wakeup) {
            switch wakeup {
            case let wakeup?:
                do {
                    try await Task.sleep(for: .seconds(max(0, wakeup - CACurrentMediaTime())))
                    lastBoundary = max(lastBoundary, wakeup)
                } catch {}
            case nil: break
            }
        }
    }

    private func normalized(_ location: CGPoint) -> CGPoint { CGPoint(x: location.x / max(surfaceSize.width, 1), y: location.y / max(surfaceSize.height, 1)) }

    private func time(at timestamp: TimeInterval) -> TimeInterval { elapsed + (resumed.map { max(0, timestamp - $0) } ?? 0) }
}
