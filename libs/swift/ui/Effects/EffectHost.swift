internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Observation
internal import QuartzCore
internal import Rendering
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceEffectClock: Equatable, Sendable {
    private var elapsed: TimeInterval = 0
    private var resumed: TimeInterval?
    private var reachedBoundary: TimeInterval = 0
    private var held: TimeInterval?

    var isRunning: Bool { resumed != nil }

    func holding(_ time: TimeInterval?) -> Self {
        var copy = self
        copy.held = time
        return copy
    }

    func time(at timestamp: @autoclosure () -> TimeInterval) -> TimeInterval { held ?? elapsed + (resumed.map { max(0, max(timestamp(), reachedBoundary) - $0) } ?? 0) }

    func timestamp(for elapsed: TimeInterval) -> TimeInterval? { resumed.map { $0 + elapsed - self.elapsed } }

    func step(at timestamp: TimeInterval, previousSample: TimeInterval?, nominalInterval: TimeInterval? = nil) -> (time: TimeInterval, timing: EffectContext.FrameTiming, nextSample: TimeInterval?) {
        let now = max(timestamp, reachedBoundary)
        let step = resumed == nil ? 0 : previousSample.map { max(0, now - $0) } ?? 0
        let timing = EffectContext.FrameTiming(presentationTimestamp: now, elapsed: step, nominalInterval: nominalInterval)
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

struct SceneLighting: Equatable, Sendable {
    let lighting: LayerLighting
    let space: UUID
}

@MainActor private final class SurfaceEffectFrameCursor {
    private var lastSampleTimestamp: TimeInterval?
    func sample(clock: SurfaceEffectClock, at timestamp: TimeInterval, nominalInterval: TimeInterval?) -> (time: TimeInterval, timing: EffectContext.FrameTiming) {
        let sampled = clock.step(at: timestamp, previousSample: lastSampleTimestamp, nominalInterval: nominalInterval)
        lastSampleTimestamp = sampled.nextSample
        return (sampled.time, sampled.timing)
    }

    func reset() { lastSampleTimestamp = nil }
}

@MemberwiseInit(.public) public struct EffectEvent: Hashable, Sendable {
    public var origin: UnitPoint = .center
    public var location: CGPoint = .zero
    public var start: TimeInterval = 0
}

struct EffectPlay {
    private static let mostEvents = 64

    let origin: UnitPoint
    let onTap: Bool
    let limit: Int
    let margin: CGFloat
    let effect: ([EffectEvent]) -> EffectChain

    init(origin: UnitPoint, onTap: Bool, limit: Int, margin: CGFloat, effect: @escaping ([EffectEvent]) -> EffectChain) {
        self.origin = origin
        self.onTap = onTap
        self.limit = min(max(0, limit), Self.mostEvents)
        self.margin = margin
        self.effect = effect
    }

    var slots: Int {
        func inline(_ events: [EffectEvent]) -> Int { effect(events).resolvedPasses(context: .idle, budget: .full).count(where: \.isInline) }
        let resting = inline([])
        return resting > 0 ? resting : min(inline([EffectEvent()]) * limit, Self.mostEvents)
    }

    func live(_ events: some Sequence<EffectEvent>, at time: TimeInterval, in size: CGSize) -> [EffectEvent] {
        events.lazy.filter { event in
            let chain = effect([event])
            return !chain.drivers.contains(.clock) || chain.animationWindows(in: EffectFrame(size: size))?.contains { window in time < window.upperBound } ?? true
        }.suffix(limit)
    }
}

private struct SurfaceEffectHostModifier<Trigger: Equatable>: ViewModifier {
    var policy = EffectPolicy()
    @Environment(\.isEnabled) private var inputEnabled
    @Environment(\.accessibilityDimFlashingLights) private var dimsFlashes
    @Environment(\.suppressesPointerHover) private var suppressesHover
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel
    @Environment(\.surfaceEffectContext) private var colors
    @Environment(\.sceneLighting?.space) private var space
    @Environment(\.effectFailures) private var failures
    @Environment(\.theme) private var theme

    @State private var appeared = false
    @State private var surfaceSize = CGSize.zero
    @State private var origin = CGPoint.zero
    @State private var held = SurfaceInteraction.idle
    @State private var events: [EffectEvent] = []
    @State private var clock = SurfaceEffectClock()
    @State private var frameCursor = SurfaceEffectFrameCursor()
    @State private var grids = FieldGrids()
    @GestureState private var drag: SurfaceInteraction?

    let effect: EffectChain
    let drivers: EffectDriver
    let isEnabled: Bool
    var layer: CGRect? = nil
    let trigger: Trigger
    let play: EffectPlay?

    private var whole: CGRect { layer ?? CGRect(origin: .zero, size: surfaceSize) }

    func body(content: Content) -> some View {
        let colors = colors.with { shown in shown.headroom = policy.headroom }
        let visible = appeared && policy.scenePhase != .background && policy.isWindowVisible
        let budget = policy.budget(isVisible: visible)
        let active = isEnabled && budget.permitsShaders
        let motionAllowed = active && visible && policy.motion.permitsMotion && !budget.isPaused
        let live = motionAllowed ? events : []
        let margin = CGFloat(live.count) * (play?.margin ?? 0)
        let shifted = live.map { event in EffectEvent(origin: event.origin, location: CGPoint(x: event.location.x + margin, y: event.location.y + margin), start: event.start) }
        let stated = play.map { play in play.effect(shifted) } ?? self.effect
        let effect = (dimsFlashes ? stated.withoutFlashes : stated).settled(in: colors)
        let rendersEffect = active && (play == nil || !live.isEmpty)
        let requested = effect.drivers(context: colors, budget: budget).union(drivers)
        let drawnSize = CGSize(width: whole.width + 2 * margin, height: whole.height + 2 * margin)
        let windows = drivers.contains(.clock) ? nil : effect.animationWindows(in: EffectFrame(size: drawnSize, context: colors, budget: budget))
        let shown = clock.holding(policy.heldTime)
        let elapsed = shown.time(at: CACurrentMediaTime())
        let clockRunning = motionAllowed && requested.contains(.clock) && (windows.map { clock.hasActiveWindow(in: $0, at: elapsed) } ?? true)
        let wakeup = motionAllowed ? windows.flatMap { clock.nextBoundary(in: $0, at: elapsed) }.flatMap(clock.timestamp(for:)) : nil
        let readsPointer = !requested.isDisjoint(with: [.hover, .drag])
        let admitsLocalInput = active && visible && !policy.effectiveActivity.isPaused && inputEnabled && inheritedChannel == nil
        let tracksHover = admitsLocalInput && !suppressesHover && requested.contains(.hover)
        let tracksDrag = admitsLocalInput && requested.contains(.drag)
        let interaction = readsPointer ? inheritedChannel?.current ?? (tracksDrag ? drag : nil) ?? held : .idle
        let still = colors.with { shown in (shown.time, shown.interaction) = (elapsed, interaction) }
        let resolved = effect.resolvedPasses(context: still, budget: budget)
        let ticks = clockRunning && (drivers.contains(.clock) || effect.resolvesOverTime || resolved.contains { pass in pass.isInline && pass.isClocked })
        let slots = max(play?.slots ?? 0, effect.resolvesOverTime ? 0 : resolved.count(where: \.isInline))
        let follow = interaction.isActive ? theme.motion.follow : theme.motion.release
        func surfaces(_ placement: EffectPass.Placement) -> EffectSurfaces {
            EffectSurfaces(
                placement: placement, chain: effect, isEnabled: rendersEffect, context: still, clock: shown, budget: budget, origin: origin, layer: layer, grids: grids, isTicking: clockRunning)
        }
        let timeline = TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !ticks)) { timelineContext in
            let nominalInterval: TimeInterval? =
                switch timelineContext.cadence {
                case .live: budget.activity.frameInterval
                case .seconds: 1.0
                case .minutes: 60.0
                @unknown default: budget.activity.frameInterval
                }
            let sampled = ticks ? frameCursor.sample(clock: clock, at: CACurrentMediaTime(), nominalInterval: nominalInterval) : nil
            content.padding(margin).motionAnimation(.custom(follow)) { view in
                view.modifier(
                    InlineEffects(interaction: interaction, isEnabled: rendersEffect, slots: slots, failures: failures, layer: layer, grids: grids) { eased in
                        let now = colors.with { shown in (shown.time, shown.interaction, shown.frameTiming) = (sampled?.time ?? elapsed, eased, sampled?.timing) }
                        return effect.resolvedPasses(context: now, budget: budget)
                    })
            }.padding(-margin)
        }
        let measured = timeline.background { surfaces(.background) }.overlay { surfaces(.overlay).allowsHitTesting(false) }.onGeometryChange(for: CGRect.self) { [space] proxy in
            proxy.bounds(lit: space)
        } action: { bounds in
            (surfaceSize, origin) = (bounds.size, bounds.origin)
        }
        let touched = measured.surfaceInteractionDemand(active && readsPointer).onPointerSample(isEnabled: tracksHover) { sample in
            held = sample.isInside ? SurfaceInteraction(phase: .hovered, normalizedLocation: normalized(sample.location)) : SurfaceInteraction(normalizedLocation: held.normalizedLocation)
        }.simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local).updating($drag) { value, interaction, _ in
                interaction = SurfaceInteraction(phase: .dragging, normalizedLocation: normalized(value.location), velocity: CGVector(dx: value.velocity.width, dy: value.velocity.height))
            }, isEnabled: tracksDrag
        ).simultaneousGesture(SpatialTapGesture().onEnded { tap in start(at: tap.location) }, isEnabled: motionAllowed && play?.onTap == true)
        return touched.onChange(of: trigger) {
            switch (motionAllowed, play) {
            case (true, let play?): start(at: CGPoint(x: play.origin.x * surfaceSize.width, y: play.origin.y * surfaceSize.height))
            default: ()
            }
        }.onChange(of: drag) { last, current in held = current == nil ? SurfaceInteraction(phase: held.phase, normalizedLocation: last?.normalizedLocation ?? held.normalizedLocation) : held }.onAppear
        { appeared = true }.onDisappear {
            appeared = false
            held = .idle
            updateClock(running: false)
        }.onChange(of: motionAllowed, initial: true) { _, running in updateClock(running: running) }.onChange(of: ticks) { _, running in
            switch running {
            case true: ()
            case false: frameCursor.reset()
            }
        }.onChange(of: tracksHover) { _, isTracking in held = isTracking ? held : SurfaceInteraction(normalizedLocation: held.normalizedLocation) }.task(id: wakeup) {
            switch wakeup {
            case let wakeup?:
                let delay = max(0, wakeup - CACurrentMediaTime())
                switch await Result(catching: { try await SuspendingClock().sleep(for: .seconds(delay)) }) {
                case .success:
                    clock.reachBoundary(wakeup)
                    events = play?.live(events, at: clock.time(at: CACurrentMediaTime()), in: surfaceSize) ?? []
                case .failure: ()
                }
            case nil: ()
            }
        }
    }

    private func normalized(_ location: CGPoint) -> CGPoint {
        switch whole.width.isFinite && whole.height.isFinite && whole.width > 0 && whole.height > 0 {
        case true: CGPoint(x: (location.x - whole.minX) / whole.width, y: (location.y - whole.minY) / whole.height)
        case false: CGPoint(x: 0.5, y: 0.5)
        }
    }

    private func updateClock(running: Bool) {
        clock.setRunning(running, at: CACurrentMediaTime())
        frameCursor.reset()
        events = running ? events : []
    }

    private func start(at location: CGPoint) {
        let time = clock.time(at: CACurrentMediaTime())
        let place = normalized(location)
        switch (clock.isRunning, play) {
        case (true, let play?): events = play.live(events + [EffectEvent(origin: UnitPoint(x: place.x, y: place.y), location: location, start: time)], at: time, in: surfaceSize)
        default: ()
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

@Animatable struct InlineEffects: ViewModifier {
    var interaction: SurfaceInteraction
    let isEnabled: Bool
    let slots: Int
    let failures: EffectFailures?
    let layer: CGRect?
    let grids: FieldGrids
    let resolve: (SurfaceInteraction) -> [ResolvedEffectPass]

    func body(content: Content) -> some View {
        let steps = resolve(interaction).compactMap { pass -> InlineSteps.Step? in
            switch pass.pass {
            case .inline(let draw): InlineSteps.Step(draw: isEnabled && pass.isEnabled ? draw : nil, frame: pass.frame)
            case .surface: nil
            }
        }
        let empty = InlineSteps.Step(draw: nil, frame: EffectFrame(size: .zero))
        let all = InlineSteps(steps + repeatElement(empty, count: max(0, slots - steps.count)), reporting: failures, showing: layer, reading: grids.observed)
        content.modifier(InlinePassModifier(steps: all, index: 0))
    }
}

struct EffectSurfaces: View {
    let placement: EffectPass.Placement
    let chain: EffectChain
    let isEnabled: Bool
    let context: EffectContext
    let clock: SurfaceEffectClock
    let budget: EffectBudget
    let origin: CGPoint
    let layer: CGRect?
    let grids: FieldGrids
    let isTicking: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !(isTicking && chain.resolvesOverTime))) { _ in
            layers(in: context.with { shown in shown.time = isTicking && chain.resolvesOverTime ? clock.time(at: CACurrentMediaTime()) : shown.time })
        }
    }

    private func layers(in context: EffectContext) -> some View {
        let layers = chain.resolvedPasses(context: context, budget: budget).compactMap { pass in
            switch pass.pass {
            case .surface(placement, let configuration, let cadence, let pipelines, let limit, let encode):
                Optional(
                    (
                        id: pass.id, configuration: configuration, cadence: pass.isClocked && !isTicking && cadence == .display ? EffectPass.Cadence.demand : cadence, pipelines: pipelines,
                        limit: limit, encode: encode, enabled: isEnabled && pass.isEnabled
                    ))
            case .inline, .surface: nil
            }
        }
        return ZStack {
            ForEach(layers, id: \.id) { layer in
                let limit = layer.limit
                let surface = ProceduralSurface(
                    id: layer.id, chain: chain, configuration: layer.configuration, cadence: layer.cadence, pipelines: layer.pipelines, context: context, clock: clock, origin: origin,
                    whole: self.layer, encode: layer.encode
                ).environment(\.showsSurfaces, layer.enabled).opacity(layer.enabled ? limit?.mix.value ?? 1 : 0)
                switch limit?.mix.follows {
                case nil: surface
                case let mask?:
                    surface.mask {
                        Rectangle().visualEffect { [context, whole = self.layer, grids = grids.observed] view, proxy in
                            let frame = EffectFrame(size: proxy.size, context: context).viewed(in: CGRect(origin: .zero, size: proxy.size), showing: whole, reading: grids)
                            return view.applying(FieldPreview(mask).inlinePass(in: frame), isEnabled: true)
                        }
                    }
                }
            }
        }
    }
}

private struct ProceduralSurfaceState: Equatable, Sendable {
    let passID: ResolvedEffectPass.ID
    let chain: EffectChain
    let content: EffectContext
    let interaction: SurfaceInteraction
    let origin: CGPoint
    let layer: CGRect?
    let staticTime: Double?
}

private struct ProceduralSurface: View {
    @Environment(\.effectFailures) private var failures
    let id: ResolvedEffectPass.ID
    let chain: EffectChain
    let configuration: MetalSurfaceConfiguration
    let cadence: EffectPass.Cadence
    let pipelines: Set<EffectLibrary.Pipeline>
    let context: EffectContext
    let clock: SurfaceEffectClock
    let origin: CGPoint
    let whole: CGRect?
    let encode: @MainActor @Sendable (EffectTextures, EffectFrame, inout PassGraph) throws(RenderingError) -> Void

    var body: some View {
        let liveClock = clock.isRunning && cadence == .display
        let state = ProceduralSurfaceState(
            passID: id, chain: chain, content: context.content, interaction: context.interaction, origin: origin, layer: whole, staticTime: liveClock ? nil : context.time)
        let program: MetalSurfaceProgram<ProceduralSurfaceState> = .encoder { graph, drawing throws(RenderingError) in
            let live = drawing.frame.context
            let rendered = context.with { shown in
                (shown.destination, shown.frameTiming, shown.pixelLength, shown.headroom) = (live.destination, live.frameTiming, live.pixelLength, live.headroom)
                shown.time = drawing.state.staticTime ?? live.frameTiming.map { timing in clock.time(at: timing.presentationTimestamp) } ?? live.time
            }
            let view = CGRect(origin: drawing.state.origin, size: drawing.frame.bounds.size)
            try encode(drawing.textures, EffectFrame(bounds: view, context: rendered, budget: drawing.frame.budget).viewed(in: view, showing: drawing.state.layer), &graph)
        }
        MetalSurface(MetalSurfaceContent(state: state, program: program, cadence: cadence), configuration: configuration, pipelines: pipelines).onStatusChange { [failures] status in
            switch status {
            case .faulted(let error), .unavailable(let error): failures?.found([.refused(error)])
            case .idle, .preparing, .active, .paused: ()
            }
        }
    }
}

@MainActor @Observable final class EffectFailures {
    private(set) var reported: [InlinePass.Requirement] = []

    nonisolated func found(_ requirements: [InlinePass.Requirement]) {
        switch requirements.isEmpty {
        case true: ()
        case false: Task { @MainActor in reported += requirements.filter { requirement in !reported.contains(requirement) } }
        }
    }
}

private struct EffectFailureModifier: ViewModifier {
    @State private var failures = EffectFailures()
    let action: @MainActor (InlinePass.Requirement) -> Void

    func body(content: Content) -> some View {
        content.environment(\.effectFailures, failures).onChange(of: failures.reported) { earlier, reported in reported.dropFirst(earlier.count).forEach(action) }
    }
}

private final class InlineSteps: Sendable {
    struct Step: Sendable {
        let draw: (@Sendable (EffectFrame) -> InlinePass)?
        let frame: EffectFrame
    }

    let steps: [Step]
    private let failures: EffectFailures?
    private let layer: CGRect?
    private let grids: FieldGrids
    private let drawn = Mutex<(bounds: CGRect, passes: [InlinePass])?>(nil)

    init(_ steps: [Step], reporting failures: EffectFailures?, showing layer: CGRect?, reading grids: FieldGrids) {
        (self.steps, self.failures, self.layer, self.grids) = (steps, failures, layer, grids)
    }

    func pass(_ index: Int, over bounds: CGRect) -> InlinePass {
        switch drawn.withLock(\.self) {
        case let held? where held.bounds == bounds: return held.passes[index]
        case .some, nil:
            let passes = passes(over: bounds)
            drawn.withLock { held in held = (bounds, passes) }
            failures?.found(passes.compactMap(\.refusal))
            return passes[index]
        }
    }

    private func passes(over bounds: CGRect) -> [InlinePass] {
        let first: (pass: InlinePass, canvas: CGRect) = (.disabled, bounds)
        return steps.reductions(first) { last, step in
            let frame = step.frame.viewed(in: bounds, showing: layer, over: last.canvas, reading: grids)
            let pass = step.draw?(frame) ?? .disabled
            let (dx, dy) = (-pass.spread.width, -pass.spread.height)
            return (pass, last.canvas.union(last.canvas.insetBy(dx: dx, dy: dy).intersection(frame.bounds.insetBy(dx: dx, dy: dy))))
        }.dropFirst().map(\.pass)
    }
}

private struct InlinePassModifier: ViewModifier {
    @Environment(\.sceneLighting?.space) private var space
    let steps: InlineSteps
    let index: Int

    func body(content: Content) -> some View {
        switch index {
        case steps.steps.count...: content
        case 0: drawn(content.compositingGroup())
        default: drawn(content)
        }
    }

    private func drawn(_ content: some View) -> some View {
        content.visualEffect { [steps, index, space] view, proxy in view.applying(steps.pass(index, over: proxy.bounds(lit: space)), isEnabled: steps.steps[index].draw != nil) }.modifier(
            Self(steps: steps, index: index + 1))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var surfaceEffectColors: Set<Color> = []
    @Entry var sceneLighting: SceneLighting?
    @Entry var effectFailures: EffectFailures?

    var surfaceEffectContext: EffectContext { EffectContext(resolving: self, authoredColors: surfaceEffectColors) }
}

extension GeometryProxy { func bounds(lit space: UUID?) -> CGRect { CGRect(origin: space.map { space in frame(in: .named(space)).origin } ?? .zero, size: size) } }

extension View {
    public func surfaceEffect(_ effect: some SurfaceEffect, layer: CGRect? = nil, drivers: EffectDriver = [], isEnabled: Bool = true) -> some View {
        surfaceEffect(layer: layer, drivers: drivers, isEnabled: isEnabled) { effect }
    }

    public func surfaceEffect(layer: CGRect? = nil, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: () -> EffectChain) -> some View {
        let chain = effect()
        return modifier(SurfaceEffectHostModifier(effect: chain, drivers: drivers, isEnabled: isEnabled, layer: layer, trigger: false, play: nil)).environment(
            \.surfaceEffectColors, chain.authoredColors)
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

    public func surfaceEffect<Value: VectorArithmetic & Sendable>(
        animating value: Value, drivers: EffectDriver = [], isEnabled: Bool = true, @EffectChain _ effect: @escaping @Sendable (Value) -> EffectChain
    ) -> some View { modifier(AnimatedSurfaceEffect(animatableData: value, drivers: drivers, isEnabled: isEnabled, effect: effect)) }

    public func surfaceEffect(
        trigger: some Equatable, at origin: UnitPoint = .center, onTap: Bool = false, limit: Int = 4, isEnabled: Bool = true, @EffectChain _ effect: @escaping ([EffectEvent]) -> EffectChain
    ) -> some View { playing(EffectPlay(origin: origin, onTap: onTap, limit: limit, margin: 0, effect: effect), trigger: trigger, isEnabled: isEnabled) }

    public func rippleEffect(
        _ style: Ripple.Style = .water, trigger: some Equatable = false, at origin: UnitPoint = .center, onTap: Bool = true, limit: Int = 8, movesOutline: Bool = true, isEnabled: Bool = true
    ) -> some View {
        let play = EffectPlay(origin: origin, onTap: onTap, limit: min(limit, Int(warp_most_rows)), margin: movesOutline ? abs(style.amplitude) : 0) { events in
            let waves = events.map { event in Ripple.Wave(style: style, origin: event.location, startTime: event.start) }
            return EffectChain.buildExpression(Ripple(waves: waves, movesOutline: movesOutline))
        }
        return playing(play, trigger: trigger, isEnabled: isEnabled)
    }

    public func onEffectFailure(perform action: @escaping @MainActor (InlinePass.Requirement) -> Void) -> some View { modifier(EffectFailureModifier(action: action)) }

    private func playing(_ play: EffectPlay, trigger: some Equatable, isEnabled: Bool) -> some View {
        modifier(SurfaceEffectHostModifier(effect: EffectChain.buildBlock(), drivers: [], isEnabled: isEnabled, trigger: trigger, play: play)).environment(
            \.surfaceEffectColors, play.effect([EffectEvent()]).authoredColors)
    }
}

extension VisualEffect {
    func applying(_ pass: InlinePass, isEnabled: Bool) -> some VisualEffect {
        let configuration = pass.configuration
        let (shader, reach, usage) = configuration ?? (EffectDraw.plain, .zero, .colorEffect)
        let radius: CGFloat =
            switch pass {
            case .gaussianBlur(let radius) where isEnabled: radius
            case .gaussianBlur, .color, .distortion, .layer, .unsupported: 0
            }
        return colorEffect(shader, isEnabled: isEnabled && usage == .colorEffect && configuration != nil).distortionEffect(
            shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .distortionEffect
        ).layerEffect(shader, maxSampleOffset: reach, isEnabled: isEnabled && usage == .layerEffect).blur(radius: radius)
    }

    public func surfaceEffect(_ effect: some InlineSurfaceEffect, in proxy: GeometryProxy, context: EffectContext = .idle, budget: EffectBudget = .full, isEnabled: Bool = true) -> some VisualEffect {
        let active = isEnabled && effect.isEnabled(context: context, budget: budget)
        return applying(active ? effect.settled(in: context).inlinePass(in: EffectFrame(size: proxy.size, context: context, budget: budget)) : .disabled, isEnabled: active)
    }
}
