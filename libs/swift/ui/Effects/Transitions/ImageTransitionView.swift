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
    private var policy = EffectPolicy()
    @State private var state: ImageTransitionState<Key, Source>?

    private let key: Key
    private let source: Source
    private let transition: any PairedTransition
    private let duration: TimeInterval?
    private let destinationImage: (@Sendable (Source) -> Image?)?
    private let content: (Source) -> Content

    public init(
        key: Key, source: Source, transition: some PairedTransition = ImageTransition.LinearCrossfade(), duration: TimeInterval? = nil, destinationImage: (@Sendable (Source) -> Image?)? = nil,
        @ContentBuilder content: @escaping (Source) -> Content
    ) {
        self.key = key
        self.source = source
        self.transition = transition
        self.duration = duration
        self.destinationImage = destinationImage
        self.content = content
    }

    private var resolvedDuration: TimeInterval { duration.flatMap { value in value.isFinite ? max(0, value) : nil } ?? policy.budget.transitionDuration }

    public var body: some View {
        let current = state ?? ImageTransitionState(key: key, source: source)
        ZStack {
            switch current.active {
            case nil: page(key == current.presentedKey ? source : current.presentedSource)
            case let flight?:
                let incoming = key == flight.toKey ? source : flight.toSource
                let (origin, target) = flight.reversed ? (incoming, flight.fromSource) : (flight.fromSource, incoming)
                let destination = flight.transition.readsPicture ? nil : destinationImage?(target)
                ImageCrossing(flight: flight, destination: destination, origin: page(origin), target: page(target)) { state?.settle(at: CACurrentMediaTime()) }
            }
        }.clipped().environment(\.surfaceEffectColors, (current.active?.transition ?? transition).authoredColors).onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            var next = state ?? ImageTransitionState(key: key, source: source)
            next.resize(to: size)
            state = next
        }.onChange(of: key) { _, nextKey in present(nextKey, duration: resolvedDuration) }.onChange(of: policy.motion) { _, motion in (motion == .disabled ? present : nil)?(key, 0) }.onAppear {
            present(key, duration: state?.latestKey == key ? 0 : resolvedDuration)
        }
    }

    private func page(_ source: Source) -> some View { Color.clear.overlay { content(source) } }

    private func present(_ nextKey: Key, duration: TimeInterval) {
        var next = state ?? ImageTransitionState(key: nextKey, source: source)
        next.update(key: nextKey, source: source, transition: transition, at: CACurrentMediaTime(), duration: duration, motionPolicy: policy.motion)
        state = next
    }
}

extension ImageTransitionView where Source == Image, Content == Image {
    public init(key: Key, image: Image, transition: some PairedTransition = ImageTransition.LinearCrossfade(), duration: TimeInterval? = nil) {
        self.init(key: key, source: image, transition: transition, duration: duration, destinationImage: { $0 }, content: { $0.resizable() })
    }
}

private struct ImageCrossing<Key: Hashable & Sendable, Source: Sendable, Page: View>: View {
    var policy = EffectPolicy()
    let flight: ImageTransitionState<Key, Source>.Active
    let destination: Image?
    let origin: Page
    let target: Page
    let settle: () -> Void

    var body: some View {
        let budget = policy.budget
        let drawsShader = policy.drawsTransitions(in: budget)
        let runs = policy.scenePhase != .background && policy.isWindowVisible && policy.motion != .disabled
        TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !runs)) { _ in
            let progress = flight.progress(at: CACurrentMediaTime())
            let phase = flight.reversed ? 1 - progress : progress
            ZStack {
                switch destination {
                case .some where drawsShader: EmptyView()
                case nil, .some: target.compositingGroup().opacity(drawsShader ? 1 : phase)
                }
                origin.modifier(AnimatedTransition(transition: flight.transition, destination: destination, animatableData: phase)).blendMode(drawsShader ? .normal : .plusLighter)
            }.compositingGroup().onChange(of: progress >= 1, initial: true) { settle() }
        }
    }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let transition: any PairedTransition
    var destination: Image?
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
            switch (spatial, policy.motion == .disabled) {
            case (true, _): 1
            case (false, true): absence < 0.5 ? 1 : 0
            case (false, false): 1 - absence
            }
        return content.compositingGroup().opacity(opacity).visualEffect { [transition, destination, context] view, proxy in
            let pass = enabled ? transition.layer(at: CGFloat(progress), in: proxy.size, to: destination, share: share, context: context, budget: budget).inline : .disabled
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

extension EffectPolicy {
    @MainActor fileprivate func drawsTransitions(in budget: EffectBudget) -> Bool { motion.permitsMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade }
}
