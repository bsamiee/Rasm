public import CoreGraphics
public import Foundation
internal import Interface
internal import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct SurfaceEffectClock: Sendable {
    private var elapsed: TimeInterval = 0
    private var resumed: TimeInterval?
    private var reachedBoundary: TimeInterval = 0

    var isRunning: Bool { resumed != nil }

    func time(at timestamp: TimeInterval) -> TimeInterval { elapsed + (resumed.map { max(0, max(timestamp, reachedBoundary) - $0) } ?? 0) }

    func timestamp(for elapsed: TimeInterval) -> TimeInterval? { resumed.map { $0 + elapsed - self.elapsed } }

    mutating func setRunning(_ running: Bool, at timestamp: TimeInterval) {
        let now = max(timestamp, reachedBoundary)
        elapsed = time(at: now)
        resumed = running ? now : nil
    }

    mutating func reachBoundary(_ timestamp: TimeInterval) { reachedBoundary = max(reachedBoundary, timestamp) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func surfaceEffect(_ effect: some SurfaceEffect, drivers: EffectDriver = [], isEnabled: Bool = true) -> some View { surfaceEffect(drivers: drivers, isEnabled: isEnabled) { effect } }

    public func surfaceEffect(drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: () -> EffectChain) -> some View {
        let chain = effect()
        return modifier(SurfaceEffectHostModifier(effect: chain, drivers: drivers, isEnabled: isEnabled, trigger: false, ripple: nil)).environment(\.surfaceEffectColors, chain.authoredColors)
    }

    public func surfaceEffectBackground<Source: View>(drivers: EffectDriver = [], isEnabled: Bool = true, @ViewBuilder source: () -> Source, @EffectChain _ effects: () -> EffectChain) -> some View {
        let chain = effects()
        return background { source().surfaceEffect(chain, drivers: drivers, isEnabled: isEnabled).allowsHitTesting(false).accessibilityHidden(true) }.surfaceInteractionScope()
    }

    public func surfaceEffectBackground(
        frame: CGImage?, scale: CGFloat, sourceCropInPixels: CGRect? = nil, fallback: Material = .regular, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effects: () -> EffectChain
    ) -> some View {
        let cropped: CGImage? = frame.flatMap { image in
            switch sourceCropInPixels {
            case let crop?:
                let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                return !crop.isEmpty && bounds.contains(crop.integral) ? image.cropping(to: crop.integral) : nil
            case nil: return image
            }
        }
        let chain = effects()
        return background {
            Group {
                switch (cropped, scale.isFinite && scale > 0, isEnabled) {
                case (let image?, true, _):
                    GeometryReader { proxy in Image(decorative: image, scale: scale).frame(width: proxy.size.width, height: proxy.size.height).clipped() }.surfaceEffect(
                        chain, drivers: drivers, isEnabled: isEnabled)
                case (_, _, true): Rectangle().fill(fallback)
                default: EmptyView()
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.surfaceInteractionScope()
    }

    public func rippleEffect(
        trigger: some Equatable = false, at origin: UnitPoint = .center, onTap: Bool = true, isEnabled: Bool = true,
        wave: @escaping (CGPoint, TimeInterval) -> WarpEffect.RippleWave = { point, start in WarpEffect.RippleWave(origin: point, startTime: start) }
    ) -> some View { modifier(SurfaceEffectHostModifier(effect: EffectChain.buildBlock(), drivers: [], isEnabled: isEnabled, trigger: trigger, ripple: (origin, onTap, wave))) }
}

extension VisualEffect {
    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        return applying(active ? effect.inlinePass(in: proxy.size, context: context, budget: budget) : .disabled, isEnabled: active)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry fileprivate var surfaceEffectColors: Set<Color> = []

    fileprivate var surfaceEffectContext: EffectContext { EffectContext(resolving: self, authoredColors: surfaceEffectColors) }
}

private struct SurfaceEffectHostModifier<Trigger: Equatable>: ViewModifier {
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.systemPrefersReducedResourceUsage) private var prefersReducedResourceUsage
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var inputEnabled
    @Environment(\.suppressesPointerHover) private var suppressesHover
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel
    @Environment(\.surfaceEffectContext) private var colors

    @State private var appeared = false
    @State private var surfaceSize = CGSize.zero
    @State private var hoverLocation: CGPoint?
    @State private var waves: [WarpEffect.RippleWave] = []
    @State private var clock = SurfaceEffectClock()
    @GestureState private var drag: SurfaceInteraction?

    let effect: EffectChain
    let drivers: EffectDriver
    let isEnabled: Bool
    let trigger: Trigger
    let ripple: (origin: UnitPoint, onTap: Bool, wave: (CGPoint, TimeInterval) -> WarpEffect.RippleWave)?

    func body(content: Content) -> some View {
        let budget = EffectPowerState.shared.budget(for: renderActivity, motion: motionPolicy, reducedResourceUsage: prefersReducedResourceUsage)
        let active = isEnabled && budget.permitsShaders
        let visible = appeared && scenePhase != .background
        let motionAllowed = active && visible && motionPolicy.permitsAmbientMotion && !budget.isPaused
        let elapsed = clock.time(at: CACurrentMediaTime())
        let effect = ripple == nil ? self.effect : EffectChain.buildExpression(WarpEffect.ripple(waves: motionAllowed ? waves : []))
        let rendersEffect = active && (ripple == nil || (motionAllowed && !waves.isEmpty))
        let requested = effect.drivers(reducesTransparency: colors.reduceTransparency).union(drivers)
        let windows = drivers.contains(.clock) ? nil : effect.animationWindows(in: surfaceSize, budget: budget, reducesTransparency: colors.reduceTransparency)
        let clockRunning = motionAllowed && requested.contains(.clock) && (windows.map { $0.contains { $0.contains(elapsed) } } ?? true)
        let nextBoundary = windows?.lazy.compactMap { interval -> Double? in
            switch elapsed {
            case ..<interval.lowerBound: interval.lowerBound
            case interval: interval.upperBound
            default: nil
            }
        }.min()
        let wakeup = motionAllowed ? nextBoundary.flatMap(clock.timestamp(for:)) : nil
        let admitsLocalInput = active && visible && !renderActivity.isPaused && inputEnabled && inheritedChannel == nil
        let tracksHover = admitsLocalInput && !suppressesHover && requested.contains(.hover)
        let tracksDrag = admitsLocalInput && requested.contains(.drag)
        let hover = (tracksHover ? hoverLocation : nil).map { SurfaceInteraction(phase: .hovered, normalizedLocation: normalized($0)) }
        let interaction = inheritedChannel?.current ?? (tracksDrag ? drag : nil) ?? hover ?? .idle
        let timeline = TimelineView(.animation(minimumInterval: [budget.frameInterval, renderActivity.frameInterval].compactMap(\.self).max(), paused: !clockRunning)) { _ in
            let context = colors.withTime(clock.time(at: CACurrentMediaTime()), interaction: interaction)
            content.modifier(EffectPassModifier(passes: effect.resolvedPasses(context: context, budget: budget), isEnabled: rendersEffect, context: context, clock: clock))
        }
        return timeline.onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            surfaceSize = size
        }.surfaceInteractionDemand(active && !requested.isDisjoint(with: [.hover, .drag])).onPointerSample(isEnabled: tracksHover) { sample in hoverLocation = sample.isInside ? sample.location : nil }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local).updating($drag) { value, interaction, _ in
                    interaction = SurfaceInteraction(phase: .dragging, normalizedLocation: normalized(value.location), velocity: CGVector(dx: value.velocity.width, dy: value.velocity.height))
                }, isEnabled: tracksDrag
            ).simultaneousGesture(SpatialTapGesture().onEnded { event in emitRipple(at: event.location) }, isEnabled: motionAllowed && ripple?.onTap == true).onChange(of: trigger) {
                switch (motionAllowed, ripple) {
                case (true, let ripple?): emitRipple(at: CGPoint(x: ripple.origin.x * surfaceSize.width, y: ripple.origin.y * surfaceSize.height))
                default: ()
                }
            }.onAppear { appeared = true }.onDisappear {
                appeared = false
                hoverLocation = nil
                updateClock(running: false)
            }.onChange(of: motionAllowed, initial: true) { _, running in updateClock(running: running) }.onChange(of: tracksHover) { _, isTracking in hoverLocation = isTracking ? hoverLocation : nil }
            .task(id: wakeup) {
                switch wakeup {
                case let wakeup?:
                    switch await Result(catching: { try await Task.sleep(for: .seconds(max(0, wakeup - CACurrentMediaTime()))) }) {
                    case .success:
                        clock.reachBoundary(wakeup)
                        let elapsed = clock.time(at: CACurrentMediaTime())
                        waves.removeAll { $0.lifetime?.contains(elapsed) != true }
                    case .failure: ()
                    }
                case nil: ()
                }
            }
    }

    private func normalized(_ location: CGPoint) -> CGPoint { CGPoint(x: location.x / max(surfaceSize.width, 1), y: location.y / max(surfaceSize.height, 1)) }

    private func updateClock(running: Bool) {
        clock.setRunning(running, at: CACurrentMediaTime())
        waves = running ? waves : []
    }

    private func emitRipple(at location: CGPoint) {
        let time = clock.time(at: CACurrentMediaTime())
        switch (clock.isRunning, ripple) {
        case (true, let ripple?):
            let live = (waves + [ripple.wave(location, time)]).filter { wave in wave.lifetime?.contains(time) == true }
            waves = Array(live.suffix(WarpEffect.rippleCapacity))
        default: ()
        }
    }
}
