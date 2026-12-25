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
        public let transition: ImageTransition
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

    public mutating func update(key: Key, source: Source, transition: ImageTransition, at timestamp: TimeInterval, duration: TimeInterval, motionPolicy: Motion.Policy) {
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
    @Environment(\.surfaceEffectContext) private var context
    @State private var state: ImageTransitionState<Key, Source>?
    @State private var appeared = false

    private let key: Key
    private let source: Source
    private let transition: ImageTransition
    private let duration: TimeInterval?
    private let destinationImage: (@Sendable (Source) -> Image?)?
    private let content: (Source) -> Content

    public init(
        key: Key, source: Source, transition: ImageTransition = .linearCrossfade(), duration: TimeInterval? = nil, destinationImage: (@Sendable (Source) -> Image?)? = nil,
        @ContentBuilder content: @escaping (Source) -> Content
    ) {
        self.key = key
        self.source = source
        self.transition = transition
        self.duration = duration
        self.destinationImage = destinationImage
        self.content = content
    }

    public var body: some View {
        let visible = appeared && policy.scenePhase != .background && policy.isWindowVisible
        let budget = policy.budget(isVisible: visible)
        let currentState = state ?? ImageTransitionState(key: key, source: source)
        let activeTransition = currentState.active
        let usesShader = policy.motion.permitsMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade
        let resolvedDuration = duration.flatMap { value in value.isFinite ? max(0, value) : nil } ?? budget.transitionDuration
        let animates = activeTransition != nil && visible && policy.motion != .disabled && resolvedDuration > 0
        TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !animates)) { _ in
            let now = CACurrentMediaTime()
            let progress = activeTransition.map { $0.progress(at: now) } ?? 1
            GeometryReader { proxy in
                let size = proxy.size
                ZStack {
                    switch activeTransition {
                    case nil: content(key == currentState.presentedKey ? source : currentState.presentedSource).frame(width: size.width, height: size.height)
                    case let flight? where progress >= 1 || policy.motion == .disabled || resolvedDuration <= 0:
                        content(key == flight.toKey ? source : flight.toSource).frame(width: size.width, height: size.height)
                    case let flight? where usesShader:
                        let incoming = key == flight.toKey ? source : flight.toSource
                        let (origin, target, phase) = flight.reversed ? (incoming, flight.fromSource, 1 - progress) : (flight.fromSource, incoming, progress)
                        let transition = flight.transition
                        let destination = transition.maskImage == nil ? destinationImage?(target) : nil
                        switch destination {
                        case nil: content(target).frame(width: size.width, height: size.height)
                        case .some: EmptyView()
                        }
                        content(origin).frame(width: size.width, height: size.height).compositingGroup().visualEffect { [context] view, layerProxy in
                            let pass = transition.pass(in: layerProxy.size, progress: CGFloat(phase), destination: destination, context: context, budget: budget)
                            return view.applying(pass, isEnabled: phase > 0)
                        }
                    case let flight?:
                        let incoming = key == flight.toKey ? source : flight.toSource
                        ZStack {
                            content(flight.fromSource).frame(width: size.width, height: size.height).compositingGroup().opacity(1 - progress)
                            content(incoming).frame(width: size.width, height: size.height).compositingGroup().opacity(progress).blendMode(.plusLighter)
                        }.compositingGroup()
                    }
                }.frame(width: size.width, height: size.height).clipped()
            }.onChange(of: progress >= 1) { _, finished in (finished ? $state : nil)?.wrappedValue?.settle(at: CACurrentMediaTime()) }
        }.environment(\.surfaceEffectColors, (activeTransition?.transition ?? transition).authoredColors).onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            var next = state ?? ImageTransitionState(key: key, source: source)
            next.resize(to: size)
            state = next
        }.onChange(of: key) { _, nextKey in present(nextKey, duration: resolvedDuration) }.onChange(of: policy.motion) { _, motion in (motion == .disabled ? present : nil)?(key, 0) }.onAppear {
            appeared = true
            present(key, duration: state?.latestKey == key ? 0 : resolvedDuration)
        }.onDisappear { appeared = false }
    }

    private func present(_ nextKey: Key, duration: TimeInterval) {
        var next = state ?? ImageTransitionState(key: nextKey, source: source)
        next.update(key: nextKey, source: source, transition: transition, at: CACurrentMediaTime(), duration: duration, motionPolicy: policy.motion)
        state = next
    }
}

extension ImageTransitionView where Source == Image, Content == Image {
    public init(key: Key, image: Image, transition: ImageTransition = .linearCrossfade(), duration: TimeInterval? = nil) {
        self.init(key: key, source: image, transition: transition, duration: duration, destinationImage: { $0 }, content: { $0.resizable() })
    }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let transition: ImageTransition
    var replaces = false
    var animatableData: Double

    @MainActor func body(content: Content) -> some View {
        let arrives = replaces && animatableData < 0
        let progress = transitionProgress(arrives ? 1 + animatableData : animatableData)
        let absence = Double(arrives ? 1 - progress : progress)
        let budget = policy.budget
        let spatial = policy.motion.permitsMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade
        let enabled = spatial && absence > 0
        let share: ImageTransition.Share = arrives ? .arriving : replaces ? .leaving : .whole
        let crossfadeOpacity: Double =
            switch (spatial, policy.motion == .disabled) {
            case (true, _): 1
            case (false, true): absence < 0.5 ? 1 : 0
            case (false, false): 1 - absence
            }
        return content.compositingGroup().opacity(crossfadeOpacity).visualEffect { [transition, context] view, proxy in
            let pass = enabled ? transition.pass(in: proxy.size, progress: CGFloat(progress), destination: nil, share: share, context: context, budget: budget) : .disabled
            return view.applying(pass, isEnabled: enabled)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageTransition: Transition {
    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)).environment(\.surfaceEffectColors, authoredColors)
    }
}

public struct ImageReplacement: Transition {
    fileprivate let transition: ImageTransition

    public static var properties: TransitionProperties { ImageTransition.properties }

    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedTransition(transition: transition, replaces: true, animatableData: phase.value)).environment(\.surfaceEffectColors, transition.authoredColors)
    }
}

extension ImageTransition { public var replacement: ImageReplacement { ImageReplacement(transition: self) } }
