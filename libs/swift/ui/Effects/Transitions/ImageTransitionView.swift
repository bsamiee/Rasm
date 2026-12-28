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
        public let duration: TimeInterval
        public let startProgress: Double
        fileprivate var reversed = false

        public func progress(at timestamp: TimeInterval) -> Double {
            let validStart = startProgress.isFinite ? min(max(startProgress, 0), 1) : 0
            let elapsed = max(0, timestamp - startedAt)
            return duration.isFinite && duration > 0 ? min(validStart + (1 - validStart) * (elapsed / duration), 1) : 1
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

    public mutating func update(key: Key, source: Source, transition: any PairedTransition, at timestamp: TimeInterval, duration: TimeInterval, motionPolicy: Motion.Policy) {
        let effectiveDuration = duration.isFinite ? max(0, duration) : 0
        switch active {
        case _ where motionPolicy == .disabled || effectiveDuration <= 0:
            presentedKey = key
            presentedSource = source
            active = nil
        case nil where key == presentedKey: presentedSource = source
        case nil:
            active = Active(
                fromKey: presentedKey, fromSource: presentedSource, toKey: key, toSource: source, transition: transition, startedAt: timestamp, duration: effectiveDuration, startProgress: 0)
        case let flight? where key == flight.toKey: active?.toSource = source
        case let flight? where key == flight.fromKey:
            let current = flight.progress(at: timestamp)
            let reversedStart = 1 - current
            let remainingDuration = effectiveDuration * current
            presentedKey = flight.toKey
            presentedSource = flight.toSource
            active = Active(
                fromKey: flight.toKey, fromSource: flight.toSource, toKey: key, toSource: source, transition: flight.transition, startedAt: timestamp, duration: remainingDuration,
                startProgress: reversedStart, reversed: !flight.reversed)
        case let flight?:
            let current = flight.progress(at: timestamp)
            let anchor = current >= 0.5 ? (key: flight.toKey, source: flight.toSource) : (key: flight.fromKey, source: flight.fromSource)
            presentedKey = anchor.key
            presentedSource = anchor.source
            active = Active(fromKey: anchor.key, fromSource: anchor.source, toKey: key, toSource: source, transition: transition, startedAt: timestamp, duration: effectiveDuration, startProgress: 0)
        }
    }

    @discardableResult public mutating func settle(at timestamp: TimeInterval) -> Bool {
        switch active {
        case let flight? where flight.progress(at: timestamp) >= 1:
            presentedKey = flight.toKey
            presentedSource = flight.toSource
            active = nil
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

        static func == (lhs: Input, rhs: Input) -> Bool { lhs === rhs }
    }

    private var policy = EffectPolicy()
    @State private var state: ImageTransitionState<Key, Source>

    private let input: Input
    private let transition: any PairedTransition
    private let duration: TimeInterval?
    private let destinationImage: (@Sendable (Source) -> Image?)?
    private let content: (Source) -> Content

    public init(
        key: Key, source: Source, transition: some PairedTransition = ImageTransition.LinearCrossfade(), duration: TimeInterval? = nil, destinationImage: (@Sendable (Source) -> Image?)? = nil,
        @ContentBuilder content: @escaping (Source) -> Content
    ) {
        _state = State(initialValue: ImageTransitionState(key: key, source: source))
        input = Input(key: key, source: source)
        self.transition = transition
        self.duration = duration
        self.destinationImage = destinationImage
        self.content = content
    }

    public var body: some View {
        let destination = state.active.flatMap { flight in destinationImage?(flight.reversed ? flight.fromSource : flight.toSource) }
        ImageCrossing(state: state, destination: destination, content: content) { state.settle(at: CACurrentMediaTime()) }
            .environment(\.surfaceEffectColors, (state.active?.transition ?? transition).authoredColors)
            .onChange(of: input, initial: true) { present() }.onChange(of: policy.motion.permitsCrossfade) { present() }
    }

    private func present() {
        let interval = duration.flatMap { value in value.isFinite ? max(0, value) : nil } ?? policy.budget.transitionDuration
        state.update(key: input.key, source: input.source, transition: transition, at: CACurrentMediaTime(), duration: interval, motionPolicy: policy.motion)
    }
}

extension ImageTransitionView where Source == Image, Content == Image {
    public init(key: Key, image: Image, transition: some PairedTransition = ImageTransition.LinearCrossfade(), duration: TimeInterval? = nil) {
        self.init(key: key, source: image, transition: transition, duration: duration, destinationImage: { $0 }, content: { $0.resizable() })
    }
}

private struct ImageCrossing<Key: Hashable & Sendable, Source: Sendable, Page: View>: View {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let state: ImageTransitionState<Key, Source>
    let destination: Image?
    let content: (Source) -> Page
    let settle: () -> Void

    var body: some View {
        let flight = state.active
        let budget = policy.budget
        let runs = flight != nil && policy.scenePhase != .background && policy.isWindowVisible && policy.motion.permitsCrossfade
        let transition = policy.drawsTransitions(in: budget) ? flight?.transition : nil
        let reversed = flight?.reversed == true
        let pictured = transition != nil && destination != nil
        let visible = pictured && !reversed ? state.presentedKey : state.latestKey
        let pages: [(key: Key, page: Page)] = [(state.presentedKey, content(state.presentedSource))] + (flight.map { [($0.toKey, content($0.toSource))] } ?? [])
        GeometryReader { proxy in
            let size = proxy.size
            let step = transition != nil && !pictured ? (size.height / context.pixelLength).rounded(.up) * context.pixelLength : 0
            TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !runs)) { _ in
                let progress = flight?.progress(at: CACurrentMediaTime()) ?? 0
                let phase = CGFloat(reversed ? 1 - progress : progress)
                let pass = transition?.layer(at: phase, in: size, to: destination, separation: reversed ? -step : step, context: context, budget: budget)
                ZStack {
                    ForEach(pages, id: \.key) { item in
                        let current = item.key == visible
                        let weight = item.key == state.presentedKey ? 1 - progress : progress
                        let opacity: Double = pictured && !current ? 0 : 1
                        Color.clear.frame(width: size.width, height: size.height).overlay { item.page }.clipped()
                            .opacity(pass == nil ? weight : opacity).offset(y: current ? 0 : step)
                            .blendMode(pass == nil && flight != nil ? .plusLighter : .normal)
                            .allowsHitTesting(current).accessibilityHidden(!current).transition(.identity)
                    }
                }.frame(height: size.height + step, alignment: .top).compositingGroup().visualEffect { view, _ in
                    view.applying(pass ?? .disabled, isEnabled: pass != nil)
                }.onChange(of: progress >= 1, initial: true) { settle() }
            }
        }.clipped()
    }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.surfaceEffectContext) private var context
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
        let absence = Double(transitionProgress(away))
        let budget = policy.budget
        let spatial = policy.drawsTransitions(in: budget)
        let enabled = spatial && absence > 0
        let opacity: Double =
            switch (spatial, policy.motion, share) {
            case (true, _, _): 1
            case (false, .disabled, .arriving): progress >= 0.5 ? 1 : 0
            case (false, .disabled, _): progress < 0.5 ? 1 : 0
            case (false, _, _): 1 - absence
            }
        return content.compositingGroup().opacity(opacity).visualEffect { [transition, context] view, proxy in
            let pass = enabled ? transition.layer(at: CGFloat(progress), in: proxy.size, share: share, context: context, budget: budget) : .disabled
            return view.applying(pass, isEnabled: enabled)
        }
    }
}

public struct ImageReplacement: Transition {
    fileprivate let transition: any PairedTransition

    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedTransition(transition: transition, replaces: true, animatableData: phase.value)).environment(\.surfaceEffectColors, transition.authoredColors)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PairedTransition {
    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    @MainActor public var replacement: ImageReplacement { ImageReplacement(transition: self) }

    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)).environment(\.surfaceEffectColors, authoredColors)
    }
}

extension EffectPolicy { @MainActor fileprivate func drawsTransitions(in budget: EffectBudget) -> Bool { motion.permitsMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade } }
