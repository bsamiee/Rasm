internal import Algorithms
internal import AsyncAlgorithms
internal import Containers
public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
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

    func live(_ events: some BidirectionalCollection<EffectEvent>, at time: TimeInterval, in size: CGSize, budget: EffectBudget = .full) -> [EffectEvent] {
        let frame = EffectFrame(size: size, budget: budget).at(time)
        let active = events.reversed().lazy.filter { event in
            let chain = effect([event])
            return !chain.drivers.contains(.clock) || chain.animationWindows(in: frame)?.contains { window in time < window.upperBound } ?? true
        }
        return Array(active.prefix(max(0, min(limit, budget.liveEvents))).reversed())
    }

    @MainActor fileprivate func start(in playback: EffectPlayback, budget: EffectBudget, at point: CGPoint? = nil) {
        let size = playback.scene.size
        let time = playback.clock.time(at: CACurrentMediaTime())
        let location = point ?? CGPoint(x: origin.x * size.width, y: origin.y * size.height)
        let unit = point == nil ? origin : UnitPoint(x: location.x / size.width, y: location.y / size.height)
        let event = EffectEvent(origin: unit, location: location, start: time)
        playback.events = live(chain(playback.events, CollectionOfOne(event)), at: time, in: size, budget: budget)
    }

    func shown(_ events: [EffectEvent], movedBy margin: CGFloat) -> EffectChain {
        effect(margin == 0 ? events : events.map { event in EffectEvent(origin: event.origin, location: CGPoint(x: event.location.x + margin, y: event.location.y + margin), start: event.start) })
    }
}

@MainActor @Observable private final class EffectPlayback {
    struct Wake: Equatable {
        let moment: Double
        let clock: EffectClock
        let events: [EffectEvent]
        let size: CGSize
        let recipe: EffectChain
        let budget: EffectBudget

        @MainActor func wait(on playback: EffectPlayback, playing play: EffectPlay?) async throws(any Error) {
            let timer = SuspendingClock()
            let deadline = try CancellationError.require(timer.instant(atUptime: moment), or: .init())
            try await timer.sleep(until: deadline)
            try CancellationError.require(!Task.isCancelled && playback.clock == clock && playback.events == events && playback.scene.size == size, .init())
            let next = clock.running(true, at: moment)
            (playback.clock, playback.events) = (next, play?.live(events, at: next.time(at: CACurrentMediaTime()), in: size, budget: budget) ?? [])
        }
    }

    private(set) var clock = EffectClock()
    var events: [EffectEvent] = []
    var demand = EffectDemand() { didSet { last = demand.ticks ? last : nil } }
    var scene = CGRect.zero
    var pointer = SurfaceInteraction.idle
    @ObservationIgnored private var grids: FieldGrids?
    @ObservationIgnored private var last: TimeInterval?

    func grids(for renderer: Renderer?, isVisible: Bool) -> FieldGrids? {
        grids = isVisible ? grids.flatMap { $0.renderer === renderer ? $0 : nil } ?? FieldGrids(renderer: renderer) : nil
        return grids
    }

    func timing(at moment: TimeInterval, every interval: TimeInterval?) -> EffectContext.FrameTiming {
        let elapsed = exchange(&last, with: moment).map { max(0, moment - $0) } ?? 0
        return EffectContext.FrameTiming(presentationTimestamp: moment, elapsed: elapsed, nominalInterval: interval)
    }

    func run(_ isRunning: Bool) { (clock, last) = (clock.running(isRunning, at: CACurrentMediaTime()), nil) }

    func disappear() {
        run(false)
        (events, pointer, demand, grids) = ([], .idle, EffectDemand(), nil)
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

    @State private var appeared = false
    @State private var playback = EffectPlayback()

    let effect: EffectChain
    let drivers: EffectDriver
    let isEnabled: Bool
    var layer: CGRect? = nil
    let trigger: Trigger
    var play: EffectPlay? = nil

    func body(content: Content) -> some View {
        let bounds = playback.scene
        let visible = appeared && bounds.isFiniteNonEmpty && environment.showsSurfaces && policy.scenePhase != .background && policy.isWindowVisible
        let (activity, budget) = policy.resolved(isVisible: visible)
        let active = visible && isEnabled && environment.isEnabled && budget.permitsShaders
        let runs = active && !budget.isPaused && (play != nil || environment.accessibilityPlayAnimatedImages)
        let live = playback.events
        let shown = active && (play == nil || !live.isEmpty)
        let margin = shown ? CGFloat(live.count) * (play?.margin ?? 0) : 0
        let stated = shown ? play?.shown(live, movedBy: margin) ?? effect : EffectChain.buildBlock()
        let chain = environment.accessibilityDimFlashingLights ? stated.withoutFlashes : stated
        let clock = playback.clock.holding(policy.heldTime)
        let demand = playback.demand
        let ticks = runs && demand.ticks
        let input: EffectDriver = environment.suppressesPointerHover ? .drag : [.hover, .drag]
        let reads = shown && !activity.isPaused ? demand.drivers.intersection(input) : []
        let channel = reads.isEmpty ? nil : environment.surfaceInteractionChannel
        let tracks = !reads.isEmpty && channel == nil
        let interaction = reads.isEmpty ? .idle : reads.read(channel?.current ?? playback.pointer)
        let motion = environment.theme.motion
        let follow = interaction.isActive ? motion.follow : motion.release
        let wakeup = runs ? demand.boundary.flatMap(clock.moment(of:)).map { EffectPlayback.Wake(moment: $0, clock: clock, events: live, size: bounds.size, recipe: chain, budget: budget) } : nil
        let context = shown ? EffectContext(resolving: environment, authoredColors: chain.authoredColors).with { $0.headroom = policy.headroom } : .idle
        let sampling = chain.resolvesOverTime ? environment : nil
        let failures = shown ? environment.effectFailures : nil
        let scene = bounds.insetBy(dx: -margin, dy: -margin)
        let region = layer?.offsetBy(dx: margin, dy: margin)
        let grids = playback.grids(for: environment.effectRenderer, isVisible: shown)
        let timeline = TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !ticks)) { timeline in
            let moment = CACurrentMediaTime()
            let interval: TimeInterval? =
                switch timeline.cadence {
                case .seconds: 1
                case .minutes: 60
                case .live: budget.activity.frameInterval
                @unknown default: budget.activity.frameInterval
                }
            let frame = context.with { ($0.time, $0.frameTiming) = (clock.time(at: moment), ticks ? playback.timing(at: moment, every: interval) : nil) }
            content.padding(margin).motionAnimation(.custom(follow)) { view in
                view.modifier(
                    ResolvedEffects(
                        interaction: interaction, environment: sampling, failures: failures, chain: chain, context: frame, budget: budget, clock: clock, scene: scene, layer: region, grids: grids,
                        drivers: shown ? drivers : [], runs: runs, playback: playback))
            }.padding(-margin)
        }
        let measured = timeline.onGeometryChange(for: CGRect.self) { [space = environment.sceneLighting?.space] proxy in
            let inView = proxy.bounds(of: .scrollView).map { $0.intersects(CGRect(origin: .zero, size: proxy.size)) } ?? true
            return inView ? proxy.bounds(lit: space) : .zero
        } action: { bounds in
            playback.scene = bounds
        }
        let pointed = measured.surfaceInteractionDemand(!reads.isEmpty).onPointerSample(isEnabled: tracks, press: reads.contains(.drag) ? .init(isCancelledByEscape: false) : nil, excluding: []) {
            sample in
            let area = layer ?? CGRect(origin: .zero, size: bounds.size)
            let pointer = sample.surfaceInteraction(in: area.size, at: area.origin, phase: sample.pressedButtons.isEmpty ? nil : .dragging)
            playback.pointer = reads.read(pointer)
        }
        let limit = max(0, min(play?.limit ?? 0, budget.liveEvents))
        let player = runs && clock.isRunning && limit > 0 ? play : nil
        let tapped = pointed.simultaneousGesture(SpatialTapGesture().onEnded { player?.start(in: playback, budget: budget, at: $0.location) }, isEnabled: player?.onTap == true)
        return tapped.onChange(of: limit) { _, limit in playback.events = Array(playback.events.suffix(limit)) }.onChange(of: trigger) { player?.start(in: playback, budget: budget) }.onAppear {
            appeared = true
        }.onDisappear {
            appeared = false
            playback.disappear()
        }.onChange(of: runs, initial: true) { _, runs in playback.run(runs) }.task(id: wakeup) {
            do { try await wakeup?.wait(on: playback, playing: play) } catch is CancellationError { return } catch { failures?.found([.renderFailed(error as NSError)]) }
        }
    }
}

private nonisolated struct AnimatedSurfaceEffect<Value: VectorArithmetic & Sendable>: ViewModifier, Animatable {
    var animatableData: Value
    let drivers: EffectDriver
    let isEnabled: Bool
    let effect: @Sendable (Value) -> EffectChain

    @MainActor func body(content: Content) -> some View { content.surfaceEffect(drivers: drivers, isEnabled: isEnabled) { effect(animatableData) } }
}

@Animatable private struct ResolvedEffects: ViewModifier {
    var interaction: SurfaceInteraction
    let environment: EnvironmentValues?
    let failures: EffectFailures?
    let chain: EffectChain
    let context: EffectContext
    let budget: EffectBudget
    let clock: EffectClock
    let scene: CGRect
    let layer: CGRect?
    let grids: FieldGrids?
    let drivers: EffectDriver
    let runs: Bool
    let playback: EffectPlayback

    func body(content: Content) -> some View {
        let sampled = environment == nil ? chain : chain.sampled(at: context.time)
        let shown = context.with { shown in
            shown.interaction = interaction
            shown.resolve(sampled.authoredColors, in: environment)
        }
        let frame = EffectFrame(size: scene.size, context: shown, budget: budget).viewed(in: scene, showing: layer, reading: grids?.observed)
        let resolution = EffectResolution(sampled: sampled, in: frame, drivers: drivers)
        let steps = resolution.passes.flatMap(\.steps)
        let refusals = failures == nil ? [] : resolution.passes.flatMap(\.refusals)
        Group(subviews: content) { views in views.compositingGroup().modifier(InlinePasses(steps: steps[...], size: scene.size)) }.background { surfaces(.background, of: resolution, in: shown) }
            .overlay { surfaces(.overlay, of: resolution, in: shown).allowsHitTesting(false) }.onChange(of: resolution.demand, initial: true) { _, demand in playback.demand = demand }.onChange(
                of: refusals, initial: true
            ) { _, errors in failures?.found(errors) }
    }

    private func surfaces(_ placement: EffectPass.Placement, of resolution: EffectResolution, in context: EffectContext) -> some View {
        ZStack {
            ForEach(resolution.passes.filter { pass in pass.pass.placement == placement }) { pass in
                EffectSurface(pass: pass, runs: runs, context: context, clock: clock, scene: scene, layer: layer, failures: failures)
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
    let runs: Bool
    let context: EffectContext
    let clock: EffectClock
    let scene: CGRect
    let layer: CGRect?
    let failures: EffectFailures?

    @ContentBuilder var body: some View {
        switch pass.pass {
        case .surface(_, let configuration, let stated, let pipelines, let limit, let encode):
            let mask = pass.mask?.configuration?.shader
            let isDrawn = pass.mask == nil || mask != nil
            let draw = { @Sendable (graph: inout PassGraph, drawing: SurfaceDrawing<Drawn>) throws(RenderingError) in
                let scene = CGRect(origin: drawing.state.scene.origin, size: drawing.frame.bounds.size)
                try encode(drawing.textures, drawing.frame.viewed(in: scene, showing: drawing.state.layer), &graph)
            }
            let program: MetalSurfaceProgram<Drawn> = execution.map { policy in .encoder(on: policy, draw) } ?? .encoder(draw)
            let displays = isDrawn && runs && (pass.isRunning || !pass.effect.drivers.contains(.clock))
            let content = MetalSurfaceContent(state: Drawn(id: pass.id, effect: pass.effect, scene: scene, layer: layer), program: program, cadence: stated == .display && !displays ? .demand : stated)
            let time = pass.isRunning && content.cadence == .display ? clock : clock.holding(context.time)
            MetalSurface(content, configuration: configuration, pipelines: pipelines, in: context.restricted(to: pass.effect.authoredColors), by: time).environment(\.showsSurfaces, isDrawn)
                .environment(\.effectFailures, isDrawn ? failures : nil).opacity(isDrawn ? limit?.mix.value ?? 1 : 0).mask { if let mask { Color.white.colorEffect(mask) } else { Color.white } }
        case .inline, .draws: EmptyView()
        }
    }
}

private struct InlinePasses: ViewModifier {
    let steps: ArraySlice<InlinePass>
    let size: CGSize

    func body(content: Content) -> some View {
        switch steps.first {
        case let step?: content.visualEffect { [size] view, proxy in view.applying(step, isEnabled: proxy.size == size) }.modifier(Self(steps: steps.dropFirst(), size: size))
        case nil: content
        }
    }
}

// --- [FAILURES]

public struct EffectFailures: Sendable {
    fileprivate let inbox: AsyncStream<(action: @MainActor (RenderingError) -> Void, errors: [RenderingError])>.Continuation
    fileprivate let action: @MainActor (RenderingError) -> Void

    public func found(_ refusals: [RenderingError]) { inbox.yield((action, refusals)) }
}

private struct EffectFailureModifier: ViewModifier {
    @MainActor private final class Mount {
        lazy var batches = AsyncStream<(action: @MainActor (RenderingError) -> Void, errors: [RenderingError])>.makeStream()
        private var isLive = true

        func deliver() async {
            var reports = batches.stream.flatMap { action, errors in
                errors.enumerated().compactMap { index, error in error == .cancelled || errors[..<index].contains(error) ? nil : (action, error) }.async
            }.makeAsyncIterator()
            while let (action, error) = await reports.next(isolation: #isolation), isLive, !Task.isCancelled { action(error) }
        }

        func close() {
            isLive = false
            batches.continuation.finish()
        }
    }

    @State private var mount = Mount()

    let action: @MainActor (RenderingError) -> Void

    func body(content: Content) -> some View {
        let failures = EffectFailures(inbox: mount.batches.continuation, action: action)
        content.environment(\.effectFailures, failures).task(id: ObjectIdentifier(mount)) { [mount] in await mount.deliver() }.onDisappear {
            mount.close()
            mount = Mount()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var effectRenderer: Renderer?
    @Entry public var effectExecution: MetalSurfaceExecutionPolicy? = .sharedRunLoop()
    @Entry var sceneLighting: SceneLighting?
    @Entry public var effectFailures: EffectFailures?
}

extension GeometryProxy { func bounds(lit space: UUID?) -> CGRect { CGRect(origin: space.map { space in frame(in: .named(space)).origin } ?? .zero, size: size) } }

extension View {
    public func surfaceEffect(_ effect: some SurfaceEffect, layer: CGRect? = nil, drivers: EffectDriver = [], isEnabled: Bool = true) -> some View {
        surfaceEffect(layer: layer, drivers: drivers, isEnabled: isEnabled) { effect }
    }

    public func surfaceEffect(layer: CGRect? = nil, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: () -> EffectChain) -> some View {
        modifier(SurfaceEffectHostModifier(effect: isEnabled ? effect() : .buildBlock(), drivers: drivers, isEnabled: isEnabled, layer: layer, trigger: false))
    }

    public func surfaceEffectBackground<Source: View>(drivers: EffectDriver = [], isEnabled: Bool = true, @ContentBuilder source: () -> Source, @EffectChain _ effects: () -> EffectChain) -> some View
    { background { source().surfaceEffect(drivers: drivers, isEnabled: isEnabled, effects).allowsHitTesting(false).accessibilityHidden(true) }.surfaceInteractionScope() }

    public func surfaceEffectBackground(
        frame: CGImage?, scale: CGFloat, sourceCropInPixels: CGRect? = nil, fallback: Material = .regular, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effects: () -> EffectChain
    ) -> some View {
        let cropped: CGImage? =
            scale.isFinite && scale > 0
            ? frame.flatMap { image in
                switch sourceCropInPixels {
                case let crop?:
                    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    let pixels = crop.integral
                    return crop.isFiniteNonEmpty && bounds.contains(pixels) ? image.cropping(to: pixels) : nil
                case nil: return image
                }
            } : nil
        return background {
            Group {
                if let cropped { Image(decorative: cropped, scale: scale).resizable().surfaceEffect(drivers: drivers, isEnabled: isEnabled, effects) } else if isEnabled { Rectangle().fill(fallback) }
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
        modifier(SurfaceEffectHostModifier(effect: .buildBlock(), drivers: [], isEnabled: isEnabled, trigger: trigger, play: play))
    }
}

extension VisualEffect {
    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let settled = effect.settled(in: context)
        let frame = EffectFrame(size: proxy.size, context: context, budget: budget)
        let active = isEnabled && settled.isEnabled(context: context, budget: budget) && frame.isMeasured
        return applying(active ? settled.inlinePass(in: frame).checked() : .disabled, isEnabled: active)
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
