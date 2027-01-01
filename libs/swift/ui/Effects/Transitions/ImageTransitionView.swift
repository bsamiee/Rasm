public import CoreGraphics
public import Foundation
public import Interface
@unsafe @preconcurrency internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageTransitionState<Key: Hashable & Sendable, Source: Sendable>: Sendable {
    public struct Active: Sendable {
        public let fromKey: Key
        public let fromSource: Source
        public let toKey: Key
        public fileprivate(set) var toSource: Source
        public let transition: any PairedTransition
        public let startedAt: TimeInterval
        public let curve: UnitCurve
        fileprivate let id = UUID()
        fileprivate let interval: TimeInterval
        fileprivate let offset: TimeInterval
        fileprivate let reversed: Bool

        public var duration: TimeInterval { reversed ? offset : interval - offset }
        public var startProgress: Double { progress(at: startedAt) }
        fileprivate var end: TimeInterval { startedAt + duration }

        public func progress(at timestamp: TimeInterval) -> Double {
            let value = curve.value(at: elapsed(at: timestamp) / interval)
            return reversed ? 1 - value : value
        }

        fileprivate func elapsed(at timestamp: TimeInterval) -> TimeInterval {
            let delta = max(0, timestamp - startedAt)
            return timestamp >= end ? (reversed ? 0 : interval) : reversed ? max(0, offset - delta) : min(interval, offset + delta)
        }

        fileprivate func layer(at timestamp: TimeInterval, in frame: EffectFrame, to destination: Image?, separation: CGSize) -> InlinePass {
            let elapsed = elapsed(at: timestamp)
            let share = elapsed / interval
            let stage = TransitionStage(progress: curve.value(at: share), rate: curve.velocity(at: share) / (reversed ? -interval : interval), frame: frame.at(elapsed))
            return transition.layer(in: stage, to: destination, separation: reversed ? CGSize(width: -separation.width, height: -separation.height) : separation)
        }
    }

    private enum Presentation: Sendable {
        case page(Key, Source)
        case crossing(Active)
    }

    private var presentation: Presentation
    public private(set) var viewportSize: CGSize

    public init(key: Key, source: Source, viewportSize: CGSize = .zero) { (presentation, self.viewportSize) = (.page(key, source), viewportSize) }

    private var displayed: (key: Key, source: Source, flight: Active?) {
        switch presentation {
        case .page(let key, let source): (key, source, nil)
        case .crossing(let flight): (flight.fromKey, flight.fromSource, flight)
        }
    }

    public var active: Active? { displayed.flight }
    public var presentedKey: Key { displayed.key }
    public var presentedSource: Source { displayed.source }
    public var isTransitioning: Bool { active != nil }
    public var latestKey: Key { active?.toKey ?? presentedKey }
    public var latestSource: Source { active?.toSource ?? presentedSource }

    public mutating func resize(to size: CGSize) { viewportSize = size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0 ? size : viewportSize }

    public mutating func update(
        key: Key, source: Source, transition: any PairedTransition, at timestamp: TimeInterval, duration: TimeInterval, curve: UnitCurve = .easeInOut, motionPolicy: Motion.Policy
    ) {
        let running = active.flatMap { flight in timestamp < flight.end ? flight : nil }
        switch running {
        case _ where !motionPolicy.permitsCrossfade || !duration.isFinite || duration <= 0, nil where key == latestKey: presentation = .page(key, source)
        case var flight? where key == flight.toKey:
            flight.toSource = source
            presentation = .crossing(flight)
        case let flight:
            let back = flight.flatMap { flight in key == flight.fromKey ? flight : nil }
            let (fromKey, fromSource) = back == nil && (flight?.progress(at: timestamp) ?? 1) < 0.5 ? (presentedKey, presentedSource) : (latestKey, latestSource)
            let next = Active(
                fromKey: fromKey, fromSource: fromSource, toKey: key, toSource: source, transition: back?.transition ?? transition, startedAt: timestamp, curve: back?.curve ?? curve,
                interval: back?.interval ?? duration, offset: back?.elapsed(at: timestamp) ?? 0, reversed: back?.reversed == false)
            presentation = next.duration > 0 ? .crossing(next) : .page(key, source)
        }
    }

    @discardableResult public mutating func settle(at timestamp: TimeInterval) -> Bool { settle(active?.id, at: timestamp) }

    @discardableResult fileprivate mutating func settle(_ id: UUID?, at timestamp: TimeInterval) -> Bool {
        switch active {
        case let flight? where flight.id == id && timestamp >= flight.end:
            presentation = .page(flight.toKey, flight.toSource)
            return true
        default: return false
        }
    }
}

public struct ImageTransitionView<Key: Hashable & Sendable, Source: Sendable, Content: View>: View {
    private final class Input: Equatable, Sendable {
        let key: Key
        let source: Source

        init(key: Key, source: Source) { (self.key, self.source) = (key, source) }

        static func == (lhs: Input, rhs: Input) -> Bool {
            func same<Value: Equatable>(_ value: Value) -> Bool { value == rhs.source as? Value }
            return lhs === rhs || lhs.key == rhs.key && (lhs.source as? any Equatable).map { value in same(value) } == true
        }
    }

    @Environment(\.self) private var environment
    private var policy = EffectPolicy()

    @State private var state: ImageTransitionState<Key, Source>
    @State private var clock = EffectClock()

    private let input: Input
    private let transition: any PairedTransition
    private let duration: TimeInterval?
    private let curve: UnitCurve
    private let destinationImage: (@Sendable (Source) -> Image?)?
    private let content: (Source) -> Content

    public init(
        key: Key, source: Source, transition: some PairedTransition = .crossfade, duration: TimeInterval? = nil, curve: UnitCurve = .easeInOut, destinationImage: (@Sendable (Source) -> Image?)? = nil,
        @ContentBuilder content: @escaping (Source) -> Content
    ) {
        _state = State(initialValue: ImageTransitionState(key: key, source: source))
        input = Input(key: key, source: source)
        self.transition = transition
        self.duration = duration.flatMap { value in value.isFinite ? max(0, value) : nil }
        self.curve = curve
        self.destinationImage = destinationImage
        self.content = content
    }

    public var body: some View {
        let (demand, budget) = policy.resolved()
        let activity = budget.prefersTransitionCrossfade || policy.heldTime != nil ? demand : budget.activity
        let permits = budget.transitionDuration > 0 && duration != 0
        let runs = permits && policy.scenePhase != .background && policy.isWindowVisible && !activity.isPaused
        let flight = state.active
        let size = state.viewportSize
        let spatial = budget.prefersTransitionCrossfade || !permits || size.width <= 0 || size.height <= 0 ? nil : flight
        let frame = spatial.map { flight in EffectFrame(size: size, context: EffectContext(resolving: environment, authoredColors: flight.transition.authoredColors), budget: budget) }
        let latest = input.key == state.latestKey ? input.source : state.latestSource
        let destination = spatial.flatMap { flight in destinationImage?(flight.reversed ? flight.fromSource : latest) }
        let step = destination == nil ? frame?.pageOffset(for: size) ?? .zero : .zero
        let first = (key: state.presentedKey, page: content(flight == nil ? latest : state.presentedSource))
        let pages: [(key: Key, page: Content)] =
            flight.map { flight in
                let second = (key: flight.toKey, page: content(latest))
                return flight.reversed ? [second, first] : [first, second]
            } ?? [first]
        TimelineView(.animation(minimumInterval: activity.frameInterval, paused: flight == nil || !runs || policy.heldTime != nil)) { _ in
            let time = policy.heldTime ?? clock.time(at: CACurrentMediaTime())
            let pass = frame.flatMap { frame in spatial?.layer(at: time, in: frame, to: destination, separation: step) }
            let arrived = flight.flatMap { flight in time >= flight.end ? flight.id : nil }
            stack(pages, at: time, by: pass?.configuration == nil ? nil : pass, apart: step, pictured: destination != nil).onChange(of: pass?.refusal, initial: true) { _, refusal in
                environment.effectFailures?.found([refusal].compactMap(\.self))
            }.onChange(of: arrived, initial: true) { _, id in state.settle(id, at: time) }
        }.clipped().onGeometryChange(for: CGSize.self, of: \.size) { size in state.resize(to: size) }.onChange(of: runs) { _, runs in clock = clock.running(runs, at: CACurrentMediaTime()) }.onChange(
            of: policy.heldTime, initial: true
        ) { _, held in clock = clock.running(runs, at: CACurrentMediaTime()).holding(held) }.onChange(of: input) { present(in: budget) }.onChange(of: permits) { present(in: budget) }
    }

    private func present(in budget: EffectBudget) {
        let interval = budget.drawsTransitions ? duration ?? transition.duration(in: state.viewportSize) ?? budget.transitionDuration : min(duration ?? .infinity, budget.transitionDuration)
        let time = policy.heldTime ?? clock.time(at: CACurrentMediaTime())
        state.update(key: input.key, source: input.source, transition: transition, at: time, duration: interval, curve: curve, motionPolicy: policy.motion)
    }

    private func stack(_ pages: [(key: Key, page: Content)], at time: TimeInterval, by pass: InlinePass?, apart offset: CGSize, pictured: Bool) -> some View {
        let step = pass == nil ? .zero : offset
        let progress = pass == nil ? state.active?.progress(at: time).unitClamped ?? 1 : 1
        let edge = (step.width > 0 ? Edge.trailing : .bottom).physical(in: environment.layoutDirection)
        let distance = max(step.width, step.height)
        return ZStack {
            ForEach(pages, id: \.key) { item in
                let current = item.key == state.latestKey
                let second = item.key == pages.last?.key
                let size = second ? nil : state.viewportSize
                let alpha = pass == nil ? (current ? progress : 1 - progress) : (pictured && second ? 0 : 1)
                item.page.frame(width: size?.width, height: size?.height).clipped().compositingGroup().opacity(alpha).padding(Edge.Set(current ? edge : edge.opposite), distance).layoutPriority(
                    second ? 1 : 0
                ).blendMode(pass == nil && second && state.isTransitioning ? .plusLighter : .normal).allowsHitTesting(current).accessibilityHidden(!current).transition(.identity)
            }
        }.compositingGroup().visualEffect { view, _ in view.applying(pass ?? .disabled, isEnabled: pass != nil) }.padding(Edge.Set(edge), -distance)
    }
}

extension ImageTransitionView where Source == Image, Content == Image {
    public init(key: Key, image: Image, transition: some PairedTransition = .crossfade, duration: TimeInterval? = nil, curve: UnitCurve = .easeInOut) {
        self.init(key: key, source: image, transition: transition, duration: duration, curve: curve, destinationImage: { $0 }, content: { $0.resizable() })
    }
}

public struct ImageReplacement: Transition {
    fileprivate let transition: any PairedTransition

    public nonisolated static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    public func body(content: Content, phase: TransitionPhase) -> some View { content.modifier(AnimatedTransition(transition: transition, replaces: true, animatableData: phase.value)) }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.self) private var environment

    @State private var size = CGSize.zero

    var policy = EffectPolicy()
    let transition: any PairedTransition
    var replaces = false
    var animatableData: Double

    @MainActor func body(content: Content) -> some View {
        let entering = replaces && animatableData < 0
        let absence = (entering ? -animatableData : animatableData).unitClamped
        let progress = entering ? 1 - absence : absence
        let budget = policy.budget
        let measured = budget.drawsTransitions && absence > 0 && size.width > 0 && size.height > 0
        let pass = (measured ? transition : nil).map { transition in
            let context = EffectContext(resolving: environment, authoredColors: transition.authoredColors)
            let stage = TransitionStage(progress: progress, frame: EffectFrame(size: size, context: context, budget: budget))
            return transition.layer(in: stage, share: entering ? .arriving : replaces ? .leaving : .whole)
        }
        let enabled = pass?.configuration != nil
        let opacity = budget.transitionDuration > 0 ? 1 - absence : (progress >= 0.5) == entering ? 1 : 0
        return content.compositingGroup().opacity(enabled ? 1 : opacity).visualEffect { view, _ in view.applying(pass ?? .disabled, isEnabled: enabled) }.onGeometryChange(for: CGSize.self, of: \.size)
        { measured in size = measured }.onChange(of: pass?.refusal, initial: true) { _, refusal in environment.effectFailures?.found([refusal].compactMap(\.self)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PairedTransition {
    public static var properties: TransitionProperties { ImageReplacement.properties }

    @MainActor public var replacement: ImageReplacement { ImageReplacement(transition: self) }

    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View { content.modifier(AnimatedTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)) }
}

extension EffectBudget { fileprivate var drawsTransitions: Bool { transitionDuration > 0 && !prefersTransitionCrossfade } }
