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
        fileprivate let startShare: Double
        fileprivate var reversed = false

        public var duration: TimeInterval { interval * (1 - startShare) }
        public var startProgress: Double { curve.value(at: startShare) }

        public func progress(at timestamp: TimeInterval) -> Double { curve.value(at: share(at: timestamp)) }

        fileprivate func share(at timestamp: TimeInterval) -> Double { min(1, startShare + max(0, timestamp - startedAt) / interval) }

        fileprivate func layer(at timestamp: TimeInterval, in frame: EffectFrame, to destination: Image?, separation: CGFloat) -> InlinePass {
            let share = share(at: timestamp)
            let (progress, rate) = (curve.value(at: share), curve.velocity(at: share) / interval)
            let stage = TransitionStage(progress: reversed ? 1 - progress : progress, rate: reversed ? -rate : rate, frame: frame.at((reversed ? 1 - share : share) * interval))
            return transition.layer(in: stage, to: destination, separation: reversed ? -separation : separation)
        }
    }

    public private(set) var presentedKey: Key
    public private(set) var presentedSource: Source
    public private(set) var active: Active?
    public private(set) var viewportSize: CGSize

    public init(key: Key, source: Source, viewportSize: CGSize = .zero) {
        presentedKey = key
        presentedSource = source
        active = nil
        self.viewportSize = viewportSize
    }

    public var isTransitioning: Bool { active != nil }
    public var latestKey: Key { active?.toKey ?? presentedKey }
    public var latestSource: Source { active?.toSource ?? presentedSource }

    public mutating func resize(to size: CGSize) { viewportSize = size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0 ? size : viewportSize }

    public mutating func update(
        key: Key, source: Source, transition: any PairedTransition, at timestamp: TimeInterval, duration: TimeInterval, curve: UnitCurve = .easeInOut, motionPolicy: Motion.Policy
    ) {
        switch active {
        case _ where !motionPolicy.permitsCrossfade || !duration.isFinite || duration <= 0:
            presentedKey = key
            presentedSource = source
            active = nil
        case nil where key == presentedKey: presentedSource = source
        case nil:
            active = Active(
                fromKey: presentedKey, fromSource: presentedSource, toKey: key, toSource: source, transition: transition, startedAt: timestamp, curve: curve, interval: duration, startShare: 0)
        case let flight? where key == flight.toKey: active?.toSource = source
        case let flight? where key == flight.fromKey:
            presentedKey = flight.toKey
            presentedSource = flight.toSource
            active = Active(
                fromKey: flight.toKey, fromSource: flight.toSource, toKey: key, toSource: source, transition: flight.transition, startedAt: timestamp, curve: curve, interval: duration,
                startShare: curve.inverse.value(at: 1 - flight.progress(at: timestamp)), reversed: !flight.reversed)
        case let flight?:
            let current = flight.progress(at: timestamp)
            let anchor = current >= 0.5 ? (key: flight.toKey, source: flight.toSource) : (key: flight.fromKey, source: flight.fromSource)
            presentedKey = anchor.key
            presentedSource = anchor.source
            active = Active(fromKey: anchor.key, fromSource: anchor.source, toKey: key, toSource: source, transition: transition, startedAt: timestamp, curve: curve, interval: duration, startShare: 0)
        }
    }

    @discardableResult public mutating func settle(at timestamp: TimeInterval) -> Bool {
        switch active {
        case let flight? where flight.share(at: timestamp) >= 1:
            presentedKey = flight.toKey
            presentedSource = flight.toSource
            active = nil
            return true
        default: return false
        }
    }

    fileprivate func settled(at timestamp: TimeInterval) -> Self {
        var state = self
        state.settle(at: timestamp)
        return state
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
        self.duration = duration
        self.curve = curve
        self.destinationImage = destinationImage
        self.content = content
    }

    public var body: some View {
        let runs = policy.heldTime == nil && policy.scenePhase != .background && policy.isWindowVisible && !policy.resolved().activity.isPaused && policy.motion.permitsCrossfade
        let time = clock.holding(policy.heldTime)
        ImageCrossing(state: state, clock: time, runs: runs, destinationImage: destinationImage, content: content) { id, time in state = state.active?.id == id ? state.settled(at: time) : state }
            .onGeometryChange(for: CGSize.self, of: \.size) { size in state.resize(to: size) }.onChange(of: runs, initial: true) { _, runs in clock = clock.running(runs, at: CACurrentMediaTime()) }
            .onChange(of: input, initial: true) { present() }.onChange(of: policy.motion.permitsCrossfade) { present() }
    }

    private func present() {
        let budget = policy.budget
        let stated = duration.flatMap { value in value.isFinite ? max(0, value) : nil }
        let interval = policy.drawsTransitions(in: budget) ? stated ?? transition.duration(in: state.viewportSize) ?? budget.transitionDuration : min(stated ?? .infinity, budget.transitionDuration)
        let time = clock.holding(policy.heldTime).time(at: CACurrentMediaTime())
        state.update(key: input.key, source: input.source, transition: transition, at: time, duration: interval, curve: curve, motionPolicy: policy.motion)
    }
}

extension ImageTransitionView where Source == Image, Content == Image {
    public init(key: Key, image: Image, transition: some PairedTransition = .crossfade, duration: TimeInterval? = nil, curve: UnitCurve = .easeInOut) {
        self.init(key: key, source: image, transition: transition, duration: duration, curve: curve, destinationImage: { $0 }, content: { $0.resizable() })
    }
}

public struct ImageReplacement: Transition {
    fileprivate let transition: any PairedTransition

    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    public func body(content: Content, phase: TransitionPhase) -> some View { content.modifier(AnimatedTransition(transition: transition, replaces: true, animatableData: phase.value)) }
}

private struct ImageCrossing<Key: Hashable & Sendable, Source: Sendable, Page: View>: View {
    @Environment(\.self) private var environment
    @Environment(\.effectFailures) private var failures

    var policy = EffectPolicy()
    let state: ImageTransitionState<Key, Source>
    let clock: EffectClock
    let runs: Bool
    let destinationImage: (@Sendable (Source) -> Image?)?
    let content: (Source) -> Page
    let settle: (UUID, TimeInterval) -> Void

    var body: some View {
        let (activity, budget) = policy.resolved()
        let flight = state.active
        let spatial = policy.drawsTransitions(in: budget) ? flight : nil
        let destination = spatial.flatMap { flight in destinationImage?(flight.reversed ? flight.fromSource : flight.toSource) }
        let context = EffectContext(resolving: environment, authoredColors: spatial?.transition.authoredColors ?? [])
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: activity.frameInterval, paused: flight == nil || !runs)) { _ in
                let time = clock.time(at: CACurrentMediaTime())
                let frame = EffectFrame(size: proxy.size, context: context, budget: budget)
                let pitch = frame.pixelSize.height
                let step = destination == nil && spatial != nil ? (proxy.size.height / pitch).rounded(.up) * pitch : 0
                let pass = spatial?.layer(at: time, in: frame, to: destination, separation: step)
                pages(at: time, over: proxy.size, by: pass?.refusal == nil ? pass : nil, apart: pass?.refusal == nil ? step : 0, pictured: destination != nil).onChange(
                    of: pass?.refusal, initial: true
                ) { _, refusal in failures?.found([refusal].compactMap(\.self)) }.onChange(of: flight.flatMap { flight in flight.share(at: time) >= 1 ? flight.id : nil }, initial: true) {
                    _, arrived in arrived.map { id in settle(id, time) }
                }
            }
        }.clipped()
    }

    private func pages(at time: TimeInterval, over size: CGSize, by pass: InlinePass?, apart step: CGFloat, pictured: Bool) -> some View {
        let (flight, isPictured) = (state.active, pass != nil && pictured)
        let visible = isPictured && flight?.reversed == false ? state.presentedKey : state.latestKey
        let progress = flight?.progress(at: time) ?? 0
        let opacity: (from: Double, to: Double) = isPictured ? flight?.reversed == true ? (0, 1) : (1, 0) : pass == nil ? (1 - progress, progress) : (1, 1)
        let first = (key: state.presentedKey, page: content(state.presentedSource))
        let shown: [(key: Key, page: Page)] = [first, flight.map { target in (key: target.toKey, page: content(target.toSource)) }].compactMap(\.self)
        return ZStack {
            ForEach(shown, id: \.key) { item in
                let (isCurrent, isSource) = (item.key == visible, item.key == first.key)
                Color.clear.frame(width: size.width, height: size.height).overlay { item.page }.clipped().compositingGroup().opacity(isSource ? opacity.from : opacity.to).offset(
                    y: isCurrent ? 0 : step
                ).blendMode(pass == nil && !isSource ? .plusLighter : .normal).allowsHitTesting(isCurrent).accessibilityHidden(!isCurrent).transition(.identity)
            }
        }.frame(height: size.height + step, alignment: .top).compositingGroup().visualEffect { view, _ in view.applying(pass ?? .disabled, isEnabled: pass != nil) }.frame(
            height: size.height, alignment: .top)
    }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.self) private var environment
    @Environment(\.effectFailures) private var failures

    @State private var size = CGSize.zero

    var policy = EffectPolicy()
    let transition: any PairedTransition
    var replaces = false
    var animatableData: Double

    @MainActor func body(content: Content) -> some View {
        let (share, progress, away): (TransitionStage.Share, Double, Double) =
            switch (replaces, animatableData) {
            case (true, ..<0): (.arriving, 1 + animatableData, -animatableData)
            case (true, _): (.leaving, animatableData, animatableData)
            case (false, _): (.whole, animatableData, animatableData)
            }
        let budget = policy.budget
        let absence = away.unitClamped
        let isMeasured = policy.drawsTransitions(in: budget) && absence > 0 && size.width > 0 && size.height > 0
        let pass: InlinePass? = (isMeasured ? transition : nil).map { transition in
            let context = EffectContext(resolving: environment, authoredColors: transition.authoredColors)
            return transition.layer(in: TransitionStage(progress: progress, frame: EffectFrame(size: size, context: context, budget: budget)), share: share)
        }
        let opacity: Double =
            switch (pass?.refusal, policy.motion, share) {
            case (nil, _, _) where isMeasured: 1
            case (_, .disabled, .arriving): progress >= 0.5 ? 1 : 0
            case (_, .disabled, _): progress < 0.5 ? 1 : 0
            case (_, _, _): 1 - absence
            }
        return content.compositingGroup().opacity(opacity).visualEffect { view, _ in view.applying(pass ?? .disabled, isEnabled: pass?.refusal == nil && pass != nil) }.onGeometryChange(
            for: CGSize.self, of: \.size
        ) { measured in size = measured }.onChange(of: pass?.refusal, initial: true) { _, refusal in failures?.found([refusal].compactMap(\.self)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PairedTransition {
    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    @MainActor public var replacement: ImageReplacement { ImageReplacement(transition: self) }

    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View { content.modifier(AnimatedTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)) }
}

extension EffectPolicy { @MainActor fileprivate func drawsTransitions(in budget: EffectBudget) -> Bool { motion.permitsMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade } }
