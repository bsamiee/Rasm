internal import Concurrency
internal import Containers
public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLAYBACK]

@MemberwiseInit(.public) public struct EffectEvent: Hashable, Sendable {
    public var origin: UnitPoint = .center
    public var location: CGPoint = .zero
    public var start: TimeInterval = 0
}

struct EffectPlay {
    let origin: UnitPoint
    let onTap: Bool
    let limit: Int
    let margin: CGFloat
    let effect: ([EffectEvent]) -> EffectChain

    init(origin: UnitPoint, onTap: Bool, limit: Int, margin: CGFloat, effect: @escaping ([EffectEvent]) -> EffectChain) {
        (self.origin, self.onTap, self.limit, self.margin, self.effect) = (origin, onTap, min(max(0, limit), 64), margin, effect)
    }

    func live(_ events: some Sequence<EffectEvent>, at time: TimeInterval, in size: CGSize) -> [EffectEvent] {
        let frame = EffectFrame(size: size, context: EffectContext(time: time))
        return events.lazy.filter { event in
            let chain = effect([event])
            return !chain.drivers.contains(.clock) || chain.animationWindows(in: frame)?.contains { window in time < window.upperBound } ?? true
        }.suffix(limit)
    }

    func shown(_ events: [EffectEvent], movedBy margin: CGFloat) -> EffectChain {
        effect(events.map { event in EffectEvent(origin: event.origin, location: CGPoint(x: event.location.x + margin, y: event.location.y + margin), start: event.start) })
    }
}

@MainActor @Observable private final class EffectPlayback {
    private(set) var clock = EffectClock()
    private(set) var events: [EffectEvent] = []
    private(set) var demand = EffectDemand()
    var scene = CGRect.zero
    var pointer = SurfaceInteraction.idle
    @ObservationIgnored private var grids = FieldGrids()

    func grids(for renderer: Renderer?) -> FieldGrids {
        grids = grids.renderer === renderer ? grids : FieldGrids(renderer: renderer)
        return grids
    }

    @ObservationIgnored private var last: TimeInterval?

    func timing(at moment: TimeInterval, every interval: TimeInterval?) -> EffectContext.FrameTiming {
        defer { last = moment }
        return EffectContext.FrameTiming(presentationTimestamp: moment, elapsed: last.map { last in max(0, moment - last) } ?? 0, nominalInterval: interval)
    }

    func take(_ next: EffectDemand, ticking: Bool) {
        last = ticking ? last : nil
        var updated = next
        updated.steps = events.isEmpty ? 0 : max(demand.steps, next.steps)
        demand = updated
    }

    func run(_ isRunning: Bool) { (clock, last) = (clock.running(isRunning, at: CACurrentMediaTime()), nil) }

    func disappear() {
        run(false)
        (events, pointer, demand) = ([], .idle, EffectDemand())
    }

    func point(_ sample: PointerSample, in unit: CGPoint) {
        let kept = SurfaceInteraction(normalizedLocation: pointer.normalizedLocation)
        pointer = sample.isInside ? SurfaceInteraction(phase: .hovered, normalizedLocation: unit, velocity: sample.velocity) : kept
    }

    func follow(_ last: SurfaceInteraction?, to current: SurfaceInteraction?) {
        pointer = SurfaceInteraction(phase: pointer.phase, normalizedLocation: current == nil ? last?.normalizedLocation ?? pointer.normalizedLocation : pointer.normalizedLocation)
    }

    func hover(_ isTracking: Bool) { pointer = isTracking ? pointer : SurfaceInteraction(normalizedLocation: pointer.normalizedLocation) }

    func start(_ play: EffectPlay, at location: CGPoint, in unit: CGPoint) {
        let time = clock.time(at: CACurrentMediaTime())
        events = clock.isRunning ? play.live(events + [EffectEvent(origin: UnitPoint(x: unit.x, y: unit.y), location: location, start: time)], at: time, in: scene.size) : events
    }

    struct Wake: Equatable {
        let moment: Double
        let events: [EffectEvent]
        let size: CGSize
        let recipe: EffectChain
    }

    func wait(until wake: Wake, playing play: EffectPlay?) async {
        let (timer, started) = (SuspendingClock(), clock)
        let reached =
            switch timer.instant(atUptime: wake.moment) {
            case let deadline?: (try? await timer.sleep(until: deadline)) != nil
            case nil: false
            }
        let due = reached && !Task.isCancelled && clock == started && clock.isRunning && events == wake.events && scene.size == wake.size
        let owner = due ? self : nil
        owner?.clock = clock.reaching(wake.moment)
        owner?.events = play?.live(events, at: clock.time(at: CACurrentMediaTime()), in: scene.size) ?? []
    }
}

// --- [HOSTING]

struct SceneLighting: Equatable, Sendable {
    let lighting: LayerLighting
    let size: CGSize
    let space: UUID
}

private struct SurfaceEffectHostModifier<Trigger: Equatable>: ViewModifier {
    var policy = EffectPolicy()

    @Environment(\.self) private var environment
    @Environment(\.isEnabled) private var inputEnabled
    @Environment(\.accessibilityDimFlashingLights) private var dimsFlashes
    @Environment(\.suppressesPointerHover) private var suppressesHover
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel
    @Environment(\.sceneLighting?.space) private var space
    @Environment(\.effectFailures) private var failures
    @Environment(\.theme.motion) private var motion

    @State private var appeared = false
    @State private var playback = EffectPlayback()

    @GestureState private var drag: SurfaceInteraction?

    let effect: EffectChain
    let drivers: EffectDriver
    let isEnabled: Bool
    var layer: CGRect? = nil
    let trigger: Trigger
    var play: EffectPlay? = nil

    private var dragging: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local).updating($drag) { value, interaction, _ in
            interaction = SurfaceInteraction(phase: .dragging, normalizedLocation: unit(of: value.location), velocity: CGVector(dx: value.velocity.width, dy: value.velocity.height))
        }
    }

    private var origin: CGPoint { play.map { play in CGPoint(x: play.origin.x * playback.scene.width, y: play.origin.y * playback.scene.height) } ?? .zero }

    func body(content: Content) -> some View {
        let isVisible = appeared && policy.scenePhase != .background && policy.isWindowVisible
        let (activity, budget) = policy.resolved(isVisible: isVisible)
        let isActive = isEnabled && budget.permitsShaders
        let runs = isActive && isVisible && policy.motion.permitsMotion && !budget.isPaused
        let live = playback.events
        let margin = CGFloat(live.count) * (play?.margin ?? 0)
        let stated = play?.shown(live, movedBy: margin) ?? effect
        let chain = dimsFlashes ? stated.withoutFlashes : stated
        let clock = playback.clock.holding(policy.heldTime)
        let ticks = runs && playback.demand.ticks
        let readsPointer = !playback.demand.drivers.isDisjoint(with: [.hover, .drag])
        let admitsInput = isActive && isVisible && !activity.isPaused && inputEnabled && inheritedChannel == nil
        let tracksHover = admitsInput && !suppressesHover && playback.demand.drivers.contains(.hover)
        let tracksDrag = admitsInput && playback.demand.drivers.contains(.drag)
        let interaction = readsPointer ? inheritedChannel?.current ?? (tracksDrag ? drag : nil) ?? playback.pointer : .idle
        let follow = interaction.isActive ? motion.follow : motion.release
        let wakeup = runs ? playback.demand.boundary.flatMap(clock.moment(of:)).map { moment in EffectPlayback.Wake(moment: moment, events: live, size: playback.scene.size, recipe: chain) } : nil
        let context = EffectContext(resolving: environment, authoredColors: chain.authoredColors).with { shown in shown.headroom = policy.headroom }
        let timeline = TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !ticks)) { timeline in
            let moment = CACurrentMediaTime()
            let interval: TimeInterval? =
                switch timeline.cadence {
                case .seconds: 1
                case .minutes: 60
                case .live: budget.activity.frameInterval
                @unknown default: budget.activity.frameInterval
                }
            let shown = context.with { shown in (shown.time, shown.frameTiming) = (clock.time(at: moment), ticks ? playback.timing(at: moment, every: interval) : nil) }
            content.padding(margin).motionAnimation(.custom(follow)) { view in
                view.modifier(
                    ResolvedEffects(
                        interaction: interaction, environment: environment, failures: failures, chain: chain, context: shown, budget: budget, clock: clock,
                        scene: playback.scene.insetBy(dx: -margin, dy: -margin), layer: layer?.offsetBy(dx: margin, dy: margin), grids: playback.grids(for: environment.effectRenderer),
                        drivers: drivers, steps: playback.demand.steps, isShown: isActive && (play == nil || !live.isEmpty), runs: runs
                    ) { demand in playback.take(demand, ticking: runs && demand.ticks) })
            }.padding(-margin)
        }
        let measured = timeline.onGeometryChange(for: CGRect.self) { [space] proxy in
            proxy.bounds(lit: space)
        } action: { bounds in
            playback.scene = bounds
        }
        let hovered = measured.surfaceInteractionDemand(isActive && readsPointer).onPointerSample(isEnabled: tracksHover) { sample in playback.point(sample, in: unit(of: sample.location)) }
        let dragged = hovered.simultaneousGesture(dragging, isEnabled: tracksDrag)
        let tapped = dragged.simultaneousGesture(SpatialTapGesture().onEnded { tap in start(at: tap.location) }, isEnabled: runs && inputEnabled && play?.onTap == true)
        let followed = tapped.onChange(of: trigger) { start(at: origin) }.onChange(of: drag) { last, current in playback.follow(last, to: current) }.onChange(of: tracksHover) { _, isTracking in
            playback.hover(isTracking)
        }
        return followed.onAppear { appeared = true }.onDisappear {
            appeared = false
            playback.disappear()
        }.onChange(of: runs, initial: true) { _, runs in playback.run(runs) }.task(id: wakeup) {
            switch wakeup {
            case let wake?: await playback.wait(until: wake, playing: play)
            case nil: break
            }
        }
    }

    private func unit(of location: CGPoint) -> CGPoint {
        let whole = layer ?? CGRect(origin: .zero, size: playback.scene.size)
        return whole.width > 0 && whole.height > 0 ? CGPoint(x: (location.x - whole.minX) / whole.width, y: (location.y - whole.minY) / whole.height) : CGPoint(x: 0.5, y: 0.5)
    }

    private func start(at location: CGPoint) {
        switch play {
        case let play? where inputEnabled: playback.start(play, at: location, in: unit(of: location))
        case .some, nil: break
        }
    }
}

private nonisolated struct AnimatedSurfaceEffect<Value: VectorArithmetic & Sendable>: ViewModifier, Animatable {
    var animatableData: Value
    let drivers: EffectDriver
    let isEnabled: Bool
    let effect: @Sendable (Value) -> EffectChain

    @MainActor func body(content: Content) -> some View { content.surfaceEffect(effect(animatableData), drivers: drivers, isEnabled: isEnabled) }
}

@Animatable private struct ResolvedEffects: ViewModifier {
    var interaction: SurfaceInteraction
    let environment: EnvironmentValues
    let failures: EffectFailures?
    let chain: EffectChain
    let context: EffectContext
    let budget: EffectBudget
    let clock: EffectClock
    let scene: CGRect
    let layer: CGRect?
    let grids: FieldGrids
    let drivers: EffectDriver
    let steps: Int
    let isShown: Bool
    let runs: Bool
    let publish: (EffectDemand) -> Void

    func body(content: Content) -> some View {
        let sampled = chain.sampled(at: context.time)
        let colors = chain.resolvesOverTime ? EffectContext(resolving: environment, authoredColors: sampled.authoredColors) : context
        let shown = colors.with { shown in (shown.time, shown.interaction, shown.frameTiming, shown.headroom) = (context.time, interaction, context.frameTiming, context.headroom) }
        let frame = EffectFrame(size: scene.size, context: shown, budget: budget).viewed(in: scene, showing: layer, reading: grids.observed)
        let resolution = EffectResolution(sampled: sampled, in: frame, drivers: drivers)
        let passes = resolution.passes.flatMap(\.steps)
        let padded = passes.map { step in isShown ? step : .disabled } + repeatElement(.disabled, count: max(0, steps - passes.count))
        content.modifier(InlinePasses(steps: padded[...], size: scene.size)).background { surfaces(.background, of: resolution, in: shown) }.overlay {
            surfaces(.overlay, of: resolution, in: shown).allowsHitTesting(false)
        }.onChange(of: resolution.demand, initial: true) { _, demand in publish(demand) }.onChange(of: resolution.passes.flatMap(\.refusals), initial: true) { _, refusals in failures?.found(refusals)
        }
    }

    private func surfaces(_ placement: EffectPass.Placement, of resolution: EffectResolution, in context: EffectContext) -> some View {
        ZStack {
            ForEach(resolution.passes.filter { pass in pass.pass.placement == placement }) { pass in
                EffectSurface(pass: pass, isShown: isShown, isRunning: runs && pass.isRunning, context: context, clock: clock, scene: scene, layer: layer)
            }
        }
    }
}

private struct EffectSurface: View {
    @Environment(\.effectExecution) private var execution

    private struct Drawn: Equatable, Sendable {
        let id: ResolvedEffectPass.ID
        let effect: any SurfaceEffect
        let scene: CGRect
        let layer: CGRect?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.scene == rhs.scene && lhs.layer == rhs.layer && lhs.effect.matches(rhs.effect) }
    }

    let pass: ResolvedEffectPass
    let isShown: Bool
    let isRunning: Bool
    let context: EffectContext
    let clock: EffectClock
    let scene: CGRect
    let layer: CGRect?

    @ContentBuilder var body: some View {
        switch pass.pass {
        case .surface(_, let configuration, let stated, let pipelines, let limit, let encode):
            let isDrawn = isShown && pass.mask?.isSettled != false
            let draw = { @Sendable (graph: inout PassGraph, drawing: SurfaceDrawing<Drawn>) throws(RenderingError) in
                let scene = CGRect(origin: drawing.state.scene.origin, size: drawing.frame.bounds.size)
                try encode(drawing.textures, drawing.frame.viewed(in: scene, showing: drawing.state.layer), &graph)
            }
            let program: MetalSurfaceProgram<Drawn> = execution.map { policy in .encoder(on: policy, draw) } ?? .encoder(draw)
            let content = MetalSurfaceContent(
                state: Drawn(id: pass.id, effect: pass.effect, scene: scene, layer: layer), program: program,
                cadence: stated == .display && !isRunning && pass.effect.drivers.contains(.clock) ? .demand : stated)
            let time = isRunning && content.cadence == .display ? clock : clock.holding(context.time)
            let surface = MetalSurface(content, configuration: configuration, pipelines: pipelines, in: context.restricted(to: pass.effect.authoredColors), by: time).environment(
                \.showsSurfaces, isDrawn
            ).opacity(isDrawn ? limit?.mix.value ?? 1 : 0)
            switch pass.mask {
            case nil: surface
            case let mask?: surface.mask { Rectangle().visualEffect { view, _ in view.applying(mask, isEnabled: true) } }
            }
        case .inline, .draws: EmptyView()
        }
    }
}

private struct InlinePasses: ViewModifier {
    let steps: ArraySlice<InlinePass>
    let size: CGSize

    func body(content: Content) -> some View {
        switch (steps.first, steps.startIndex) {
        case (let step?, 0): drawn(step, over: content.compositingGroup())
        case (let step?, _): drawn(step, over: content)
        case (nil, _): content
        }
    }

    private func drawn(_ step: InlinePass, over content: some View) -> some View {
        content.visualEffect { [size] view, proxy in view.applying(step, isEnabled: proxy.size == size) }.modifier(Self(steps: steps.dropFirst(), size: size))
    }
}

// --- [FAILURES]

package struct EffectFailures: Sendable {
    fileprivate final class Mount: Sendable {
        private let batches: AsyncStream<(action: @MainActor (RenderingError) -> Void, errors: [RenderingError])>
        fileprivate let inbox: AsyncStream<(action: @MainActor (RenderingError) -> Void, errors: [RenderingError])>.Continuation

        init() { (batches, inbox) = AsyncStream.makeStream() }

        @MainActor func deliver() async { await batches.forEach { action, errors in errors.lazy.prefix { _ in !Task.isCancelled }.forEach(action) } }
    }

    fileprivate let mount: Mount
    fileprivate let action: @MainActor (RenderingError) -> Void

    package func found(_ refusals: [RenderingError]) {
        let distinct = refusals.indices.compactMap { index -> RenderingError? in
            let error = refusals[index]
            return error == .cancelled || refusals[..<index].contains(error) ? nil : error
        }
        switch distinct.first {
        case .some: mount.inbox.yield((action, distinct))
        case nil: break
        }
    }
}

private struct EffectFailureModifier: ViewModifier {
    @State private var mount = EffectFailures.Mount()

    let action: @MainActor (RenderingError) -> Void

    func body(content: Content) -> some View {
        content.environment(\.effectFailures, EffectFailures(mount: mount, action: action)).task(id: ObjectIdentifier(mount)) { await mount.deliver() }.onDisappear {
            mount.inbox.finish()
            mount = EffectFailures.Mount()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var effectRenderer: Renderer?
    @Entry public var effectExecution: MetalSurfaceExecutionPolicy? = .sharedRunLoop()
    @Entry var sceneLighting: SceneLighting?
    @Entry package var effectFailures: EffectFailures?
}

extension GeometryProxy { func bounds(lit space: UUID?) -> CGRect { CGRect(origin: space.map { space in frame(in: .named(space)).origin } ?? .zero, size: size) } }

extension View {
    public func surfaceEffect(_ effect: some SurfaceEffect, layer: CGRect? = nil, drivers: EffectDriver = [], isEnabled: Bool = true) -> some View {
        surfaceEffect(layer: layer, drivers: drivers, isEnabled: isEnabled) { effect }
    }

    public func surfaceEffect(layer: CGRect? = nil, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: () -> EffectChain) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effect(), drivers: drivers, isEnabled: isEnabled, layer: layer, trigger: false))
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
                case (let image?, true, _): Image(decorative: image, scale: scale).resizable().surfaceEffect(chain, drivers: drivers, isEnabled: isEnabled)
                case (_, _, true): Rectangle().fill(fallback)
                default: EmptyView()
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.surfaceInteractionScope()
    }

    public func surfaceEffect<Value: VectorArithmetic & Sendable>(
        animating value: Value, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: @escaping @Sendable (Value) -> EffectChain
    ) -> some View { modifier(AnimatedSurfaceEffect(animatableData: value, drivers: drivers, isEnabled: isEnabled, effect: effect)) }

    public func surfaceEffect(
        trigger: some Equatable, at origin: UnitPoint = .center, onTap: Bool = false, limit: Int = 4, isEnabled: Bool = true, @EffectChain _ effect: @escaping ([EffectEvent]) -> EffectChain
    ) -> some View { playing(EffectPlay(origin: origin, onTap: onTap, limit: limit, margin: 0, effect: effect), trigger: trigger, isEnabled: isEnabled) }

    public func rippleEffect(
        _ style: Ripple.Style = .water, trigger: some Equatable = false, at origin: UnitPoint = .center, onTap: Bool = true, limit: Int = 8, movesOutline: Bool = true, isEnabled: Bool = true
    ) -> some View {
        let play = EffectPlay(origin: origin, onTap: onTap, limit: min(limit, Int(imaging_warp_most_rows)), margin: movesOutline ? abs(style.amplitude) : 0) { events in
            let waves = events.map { event in Ripple.Wave(style: style, origin: event.location, startTime: event.start) }
            return EffectChain { Ripple(waves: waves, movesOutline: movesOutline) }
        }
        return playing(play, trigger: trigger, isEnabled: isEnabled)
    }

    public func onEffectFailure(perform action: @escaping @MainActor (RenderingError) -> Void) -> some View { modifier(EffectFailureModifier(action: action)) }

    private func playing(_ play: EffectPlay, trigger: some Equatable, isEnabled: Bool) -> some View {
        modifier(SurfaceEffectHostModifier(effect: EffectChain([]), drivers: [], isEnabled: isEnabled, trigger: trigger, play: play))
    }
}

extension VisualEffect {
    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let active = isEnabled && effect.isEnabled(context: context, budget: budget)
        return applying(active ? effect.settled(in: context).inlinePass(in: EffectFrame(size: proxy.size, context: context, budget: budget)).checked() : .disabled, isEnabled: active)
    }

    func applying(_ pass: InlinePass, isEnabled: Bool) -> some VisualEffect {
        let (shader, reach, usage) = pass.configuration ?? (EffectDraw.plain, .zero, .shapeStyle)
        let radius: CGFloat =
            switch pass {
            case .gaussianBlur(let radius) where isEnabled: radius
            case .gaussianBlur, .color, .distortion, .layer, .disabled, .awaitingField, .unsupported: 0
            }
        return colorEffect(shader, isEnabled: isEnabled && usage == .colorEffect).distortionEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .distortionEffect).layerEffect(
            shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .layerEffect
        ).blur(radius: radius)
    }
}
