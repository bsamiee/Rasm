public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import Interface
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceEffectClock: Equatable, Sendable {
    private var elapsed: TimeInterval = 0
    private var resumed: TimeInterval?
    private var reachedBoundary: TimeInterval = 0

    var isRunning: Bool { resumed != nil }

    var frozenTime: TimeInterval { elapsed }

    func time(at timestamp: TimeInterval) -> TimeInterval { elapsed + (resumed.map { max(0, max(timestamp, reachedBoundary) - $0) } ?? 0) }

    func timestamp(for elapsed: TimeInterval) -> TimeInterval? { resumed.map { $0 + elapsed - self.elapsed } }

    func step(
        at timestamp: TimeInterval, previousSample: TimeInterval?, maximumStep: TimeInterval? = 0.1, nominalInterval: TimeInterval? = nil
    ) -> (time: TimeInterval, timing: EffectContext.FrameTiming, nextSample: TimeInterval?) {
        let now = max(timestamp, reachedBoundary)
        let raw = resumed == nil ? 0 : previousSample.map { max(0, now - $0) } ?? 0
        let delta = maximumStep.flatMap { cap in cap.isFinite && cap > 0 ? min(raw, cap) : nil } ?? raw
        let timing = EffectContext.FrameTiming(presentationTimestamp: now, elapsed: delta, nominalInterval: nominalInterval)
        return (time(at: now), timing, resumed == nil ? nil : now)
    }

    func nextBoundary(in windows: [Range<Double>], at elapsed: TimeInterval) -> Double? {
        windows.lazy.compactMap { interval -> Double? in
            switch elapsed {
            case ..<interval.lowerBound: interval.lowerBound
            case interval: interval.upperBound
            default: nil
            }
        }.min()
    }

    func hasActiveWindow(in windows: [Range<Double>], at elapsed: TimeInterval) -> Bool { windows.contains { $0.contains(elapsed) } }

    mutating func setRunning(_ running: Bool, at timestamp: TimeInterval) {
        let now = max(timestamp, reachedBoundary)
        elapsed = time(at: now)
        resumed = running ? now : nil
    }

    mutating func reachBoundary(_ timestamp: TimeInterval) { reachedBoundary = max(reachedBoundary, timestamp) }
}

@MainActor private final class SurfaceEffectFrameCursor {
    private var lastSampleTimestamp: TimeInterval?
    private var wasRunning = false

    func sample(clock: SurfaceEffectClock, running: Bool, at timestamp: TimeInterval, nominalInterval: TimeInterval?) -> (time: TimeInterval, timing: EffectContext.FrameTiming) {
        let previous = running && clock.isRunning && wasRunning ? lastSampleTimestamp : nil
        let sampled = clock.step(at: timestamp, previousSample: previous, nominalInterval: nominalInterval)
        wasRunning = running && clock.isRunning
        lastSampleTimestamp = running ? sampled.nextSample : nil
        return (sampled.time, sampled.timing)
    }

    func reset() {
        lastSampleTimestamp = nil
        wasRunning = false
    }
}

private struct SurfaceEffectHostModifier<Trigger: Equatable>: ViewModifier {
    var policy = EffectPolicy()
    @Environment(\.isEnabled) private var inputEnabled
    @Environment(\.accessibilityDimFlashingLights) private var dimsFlashes
    @Environment(\.suppressesPointerHover) private var suppressesHover
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel
    @Environment(\.surfaceEffectContext) private var colors

    @State private var appeared = false
    @State private var surfaceSize = CGSize.zero
    @State private var hoverLocation: CGPoint?
    @State private var waves: [WarpEffect.Ripple.Wave] = []
    @State private var clock = SurfaceEffectClock()
    @State private var frameCursor = SurfaceEffectFrameCursor()
    @GestureState private var drag: SurfaceInteraction?

    let effect: EffectChain
    let drivers: EffectDriver
    let isEnabled: Bool
    let trigger: Trigger
    let ripple: (style: WarpEffect.Ripple.Style, origin: UnitPoint, onTap: Bool, limit: Int, movesOutline: Bool)?

    func body(content: Content) -> some View {
        let colors = colors.withTime(colors.time, headroom: policy.headroom)
        let visible = appeared && policy.scenePhase != .background && policy.isWindowVisible
        let budget = policy.budget(isVisible: visible)
        let active = isEnabled && budget.permitsShaders
        let motionAllowed = active && visible && policy.motion.permitsMotion && !budget.isPaused
        let live = motionAllowed ? waves : []
        let margin: CGFloat = ripple?.movesOutline == true ? live.reduce(0) { total, wave in total + abs(wave.style.amplitude) } : 0
        let effect: EffectChain =
            ripple.map { ripple in EffectChain.buildExpression(WarpEffect.Ripple(waves: live.map { wave in wave.offset(by: margin) }, movesOutline: ripple.movesOutline)) }
            ?? (dimsFlashes ? self.effect.withoutFlashes : self.effect)
        let rendersEffect = active && (ripple == nil || (motionAllowed && !waves.isEmpty))
        let requested = effect.drivers(context: colors, budget: budget).union(drivers)
        let drawnSize = CGSize(width: surfaceSize.width + 2 * margin, height: surfaceSize.height + 2 * margin)
        let windows = drivers.contains(.clock) ? nil : effect.animationWindows(in: drawnSize, context: colors, budget: budget)
        let elapsed = clock.isRunning ? clock.time(at: CACurrentMediaTime()) : clock.frozenTime
        let clockRunning = motionAllowed && requested.contains(.clock) && (windows.map { clock.hasActiveWindow(in: $0, at: elapsed) } ?? true)
        let wakeup = motionAllowed ? windows.flatMap { clock.nextBoundary(in: $0, at: elapsed) }.flatMap(clock.timestamp(for:)) : nil
        let readsPointer = !requested.isDisjoint(with: [.hover, .drag])
        let admitsLocalInput = active && visible && !policy.effectiveActivity.isPaused && inputEnabled && inheritedChannel == nil
        let tracksHover = admitsLocalInput && !suppressesHover && requested.contains(.hover)
        let tracksDrag = admitsLocalInput && requested.contains(.drag)
        let hover = (tracksHover ? hoverLocation : nil).map { SurfaceInteraction(phase: .hovered, normalizedLocation: normalized($0)) }
        let interaction = readsPointer ? (inheritedChannel?.current ?? (tracksDrag ? drag : nil) ?? hover ?? .idle) : .idle
        let timeline = TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !clockRunning)) { timelineContext in
            let nominalInterval: TimeInterval? =
                switch timelineContext.cadence {
                case .live: budget.activity.frameInterval
                case .seconds: 1.0
                case .minutes: 60.0
                @unknown default: budget.activity.frameInterval
                }
            let context: EffectContext =
                switch clockRunning {
                case true:
                    {
                        let sampled = frameCursor.sample(clock: clock, running: true, at: CACurrentMediaTime(), nominalInterval: nominalInterval)
                        return colors.withTime(sampled.time, interaction: interaction, frameTiming: sampled.timing)
                    }()
                case false: colors.withTime(clock.frozenTime, interaction: interaction, frameTiming: nil)
                }
            content.padding(margin).modifier(
                EffectPassModifier(chain: effect, passes: effect.resolvedPasses(context: context, budget: budget), isEnabled: rendersEffect, context: context, clock: clock)
            ).padding(-margin)
        }
        return timeline.onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            surfaceSize = size
        }.surfaceInteractionDemand(active && readsPointer).onPointerSample(isEnabled: tracksHover) { sample in hoverLocation = sample.isInside ? sample.location : nil }.simultaneousGesture(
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
        }.onChange(of: motionAllowed, initial: true) { _, running in updateClock(running: running) }.onChange(of: clockRunning) { _, running in
            switch running {
            case true: ()
            case false: frameCursor.reset()
            }
        }.onChange(of: tracksHover) { _, isTracking in hoverLocation = isTracking ? hoverLocation : nil }.task(id: wakeup) {
            switch wakeup {
            case let wakeup?:
                let delay = max(0, wakeup - CACurrentMediaTime())
                switch await Result(catching: { try await SuspendingClock().sleep(for: .seconds(delay)) }) {
                case .success:
                    clock.reachBoundary(wakeup)
                    let elapsed = clock.time(at: CACurrentMediaTime())
                    waves = waves.filter { wave in wave.lifetime(in: surfaceSize)?.contains(elapsed) == true }
                case .failure: ()
                }
            case nil: ()
            }
        }
    }

    private func normalized(_ location: CGPoint) -> CGPoint {
        switch surfaceSize.width.isFinite && surfaceSize.height.isFinite && surfaceSize.width > 0 && surfaceSize.height > 0 {
        case true: CGPoint(x: location.x / surfaceSize.width, y: location.y / surfaceSize.height)
        case false: CGPoint(x: 0.5, y: 0.5)
        }
    }

    private func updateClock(running: Bool) {
        clock.setRunning(running, at: CACurrentMediaTime())
        frameCursor.reset()
        waves = running ? waves : []
    }

    private func emitRipple(at location: CGPoint) {
        let time = clock.time(at: CACurrentMediaTime())
        switch (clock.isRunning, ripple) {
        case (true, let ripple?):
            let started = WarpEffect.Ripple.Wave(style: ripple.style, origin: location, startTime: time)
            waves = (waves + [started]).suffix(min(max(0, ripple.limit), RippleRecord.maximumWaveCount)).filter { wave in wave.lifetime(in: surfaceSize)?.contains(time) == true }
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var surfaceEffectColors: Set<Color> = []

    var surfaceEffectContext: EffectContext { EffectContext(resolving: self, authoredColors: surfaceEffectColors) }
}

extension View {
    public func surfaceEffect(_ effect: some SurfaceEffect, drivers: EffectDriver = [], isEnabled: Bool = true) -> some View { surfaceEffect(drivers: drivers, isEnabled: isEnabled) { effect } }

    public func surfaceEffect(drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: () -> EffectChain) -> some View {
        let chain = effect()
        return modifier(SurfaceEffectHostModifier(effect: chain, drivers: drivers, isEnabled: isEnabled, trigger: false, ripple: nil)).environment(\.surfaceEffectColors, chain.authoredColors)
    }

    public func surfaceEffectBackground<Source: View>(drivers: EffectDriver = [], isEnabled: Bool = true, @ContentBuilder source: () -> Source, @EffectChain _ effects: () -> EffectChain) -> some View
    {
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
        _ style: WarpEffect.Ripple.Style = .water, trigger: some Equatable = false, at origin: UnitPoint = .center, onTap: Bool = true, limit: Int = 8, movesOutline: Bool = true,
        isEnabled: Bool = true
    ) -> some View { modifier(SurfaceEffectHostModifier(effect: EffectChain.buildBlock(), drivers: [], isEnabled: isEnabled, trigger: trigger, ripple: (style, origin, onTap, limit, movesOutline))) }
}

extension VisualEffect {
    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let active = isEnabled && effect.isEnabled(context: context, budget: budget)
        return applying(active ? effect.inlinePass(in: proxy.size, context: context, budget: budget) : .disabled, isEnabled: active)
    }
}
