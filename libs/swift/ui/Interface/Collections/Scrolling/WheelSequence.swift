public import AppKit
internal import CoreGraphics
public import Foundation
internal import OrderedCollections
package import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WheelSample: Equatable, Sendable {
    public let delta: CGFloat
    public let isPrecise: Bool
    public let isOnAxis: Bool
    public let startsSequence: Bool

    let timing: WheelTiming

    public var phase: NSEvent.Phase { timing.phase }
    public var isMomentum: Bool { timing.isMomentum }
    public var timestamp: TimeInterval { timing.timestamp }
    public init(delta: CGFloat, isPrecise: Bool, isOnAxis: Bool = true, phase: NSEvent.Phase = [], isMomentum: Bool = false, timestamp: TimeInterval = 0) {
        self.delta = delta
        self.isPrecise = isPrecise
        self.isOnAxis = isOnAxis
        timing = WheelTiming(direct: isMomentum ? [] : phase, timestamp: timestamp, momentum: isMomentum ? phase : [])
        startsSequence = timing.startsSequence
    }

    public init?(_ event: NSEvent, axis: Axis) {
        switch WheelEvent(event) {
        case let wheel?: self.init(wheel, axis: axis, startsSequence: wheel.timing.startsSequence)
        case nil: return nil
        }
    }

    package init(_ wheel: WheelEvent, axis: Axis, startsSequence: Bool) {
        let (along, across) = axis == .vertical ? (wheel.delta.dy, wheel.delta.dx) : (wheel.delta.dx, wheel.delta.dy)
        delta = along
        isPrecise = wheel.unit == .points
        isOnAxis = abs(along) >= abs(across)
        timing = wheel.timing
        self.startsSequence = startsSequence
    }
}

public struct WheelSequence<Position: Equatable>: Equatable {
    // --- [STATE]

    private let ownership: WheelOwnership<Position?>

    private init(ownership: WheelOwnership<Position?>) { self.ownership = ownership }

    public static var idle: Self { Self(ownership: .idle) }
    public static var handoffDelay: Duration { WheelRoutingPolicy().momentumHandoff }

    public var pendingSnap: Self? { ownership.isAwaitingMomentum ? self : nil }
    public var pendingPosition: Position? { ownership.owner.flatMap(\.self) }
    public var withoutPosition: Self { Self(ownership: ownership.map { _ in nil }) }

    var isDirect: Bool {
        switch ownership {
        case .direct: true
        case .idle, .handoff, .momentum: false
        }
    }

    // --- [TRANSITIONS]

    public func rejectingWrite(for sample: WheelSample, committed: Bool) -> Self { sample.startsSequence && !committed ? .idle : withoutPosition }

    public func receiving(_ sample: WheelSample, position: Position, advance: (Position) -> Position?, finalize: (Position) -> Position) -> (sequence: Self, position: Position, consumed: Bool)? {
        let hasDelta = sample.delta.isFinite && sample.delta != 0
        let routed = ownership.routing(sample.timing) { sample.isOnAxis && hasDelta ? advance(position).map(Optional.some) : nil }
        let ownsPosition = pendingPosition == position
        switch (routed.startsSequence, routed.owner) {
        case (true, .some(let proposed?)) where sample.timing.stage == .impulse:
            let next = finalize(proposed)
            return next == position ? nil : (Self(ownership: routed.ownership.map { _ in nil }), next, true)
        case (true, .some(let proposed?)): return (Self(ownership: routed.ownership), proposed, true)
        case (false, .some):
            let next = ownsPosition && hasDelta && !sample.phase.contains(.cancelled) ? advance(position) ?? position : position
            let continued = routed.ownership.map { _ in ownsPosition ? next : nil }
            return (Self(ownership: continued), ownsPosition && continued.owner == nil ? finalize(next) : next, true)
        case (_, nil) where ownership.owner != nil && routed.ownership.owner == nil: return (.idle, ownsPosition ? finalize(position) : position, false)
        case (true, .some(nil)), (_, nil): return nil
        }
    }
}

extension WheelSequence: Sendable where Position: Sendable {}

package enum WheelDelivery {
    case packet(WheelEvent, native: NSEvent, location: CGPoint, onset: WheelEvent?)
    case interrupted
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class WindowWheels {
    // --- [STATE]

    private final class Receiver {
        weak var view: WheelReceiver?
        init(_ view: WheelReceiver) { self.view = view }
    }

    @MainActor private final class NativeRoute {
        weak var responder: NSView?
        private var begin: NSEvent?

        init(begin: NSEvent, responder: NSView) {
            self.begin = begin
            self.responder = responder
        }

        func deliver(_ event: NSEvent) {
            let target = responder.flatMap { view in (unsafe view.window) === event.window ? view : nil }
            switch begin.take() {
            case let onset?: target?.scrollWheel(with: onset)
            case nil: break
            }
            target?.scrollWheel(with: event)
        }
    }

    private enum Destination {
        case receiver(Receiver)
        case native(NativeRoute)
        case detached

        var receiver: Receiver? {
            switch self {
            case .receiver(let receiver): receiver
            case .native, .detached: nil
            }
        }
    }

    private struct Candidates {
        let onset: WheelEvent
        let receivers: [Receiver]
        let fallback: NativeRoute?
    }

    private static let windows = NSMapTable<NSWindow, WindowWheels>.weakToStrongObjects()
    private static let monitor = EventMonitor.local(matching: .scrollWheel) { event in
        let wheels = event.window.flatMap(windows.object(forKey:))
        return wheels?.handles(event) == true ? nil : event
    }

    private weak var window: NSWindow?
    private var receivers: OrderedDictionary<ObjectIdentifier, Receiver> = [:]
    private var ownership = WheelOwnership<Destination>.idle
    private var awaitingDirection: Candidates?
    private var observation: WindowObservation?

    private init(window: NSWindow) {
        self.window = window
        observation = WindowObservation(for: window) { [weak self, weak window] event, state in
            switch WindowInputInterruption.classify(event, state: state, window: window) {
            case .some: self?.interrupt()
            case nil: break
            }
        }
    }

    // --- [REGISTRATION]

    static func attach(_ view: WheelReceiver, in window: NSWindow) -> WindowWheels {
        _ = monitor
        let wheels = windows.object(forKey: window) ?? WindowWheels(window: window)
        windows.setObject(wheels, forKey: window)
        wheels.receivers[ObjectIdentifier(view)] = Receiver(view)
        return wheels
    }

    func detach(_ view: WheelReceiver) {
        let receiver = receivers.removeValue(forKey: ObjectIdentifier(view))
        receiver?.view = nil
        switch (receiver, ownership.owner) {
        case (let removed?, .receiver(let active)) where removed === active:
            ownership = ownership.map { _ in .detached }
            view.interrupt()
        default: break
        }
        retireIfIdle()
    }

    // --- [ROUTING]

    private func interrupt() {
        let owner = ownership.owner
        ownership = .idle
        awaitingDirection = nil
        owner?.receiver?.view?.interrupt()
        retireIfIdle()
    }

    private func retireIfIdle() { (receivers.isEmpty && ownership.owner == nil && awaitingDirection == nil ? window : nil).map(Self.windows.removeObject(forKey:)) }

    private func handles(_ event: NSEvent) -> Bool {
        switch WheelEvent(event) {
        case let sample? where sample.timing.timestamp.isFinite: return handles(event, sample: sample)
        default: return false
        }
    }

    private func handles(_ event: NSEvent, sample: WheelEvent) -> Bool {
        defer { retireIfIdle() }
        let timing = sample.timing
        let location = sample.locationInWindow
        let pending = awaitingDirection
        let candidates: Candidates? =
            switch timing.stage {
            case .impulse, .begin: self.candidates(for: event, sample: sample)
            case .update: pending
            default: nil
            }
        awaitingDirection =
            switch timing.stage {
            case .begin where candidates?.fallback != nil: candidates
            case .impulse, .preview, .ignored: awaitingDirection
            case .update where !sample.hasMotion: awaitingDirection
            default: nil
            }

        let transition = ownership.routing(
            timing, interrupt: { $0.receiver?.view?.interrupt() },
            admit: {
                sample.hasMotion
                    ? candidates.flatMap { hit in
                        let receiver = hit.receivers.first { $0.view?.receive(sample, native: event, at: hit.onset.locationInWindow, onset: hit.onset) == true }
                        return receiver.map(Destination.receiver) ?? hit.fallback.map(Destination.native)
                    } : nil
            })
        ownership = transition.ownership
        switch (timing.stage, transition.startsSequence, transition.owner) {
        case (_, true, .receiver): return true
        case (_, false, .receiver(let receiver)):
            _ = receiver.view?.receive(sample, native: event, at: location, onset: nil)
            return true
        case (_, _, .native(let route)):
            route.deliver(event)
            return true
        case (_, _, .detached): return true
        case (.release, _, nil), (.cancel, _, nil):
            pending?.fallback?.deliver(event)
            return pending?.fallback != nil
        case (.begin, _, nil), (.update, _, nil): return awaitingDirection?.fallback != nil
        default: return false
        }
    }

    private func candidates(for event: NSEvent, sample: WheelEvent) -> Candidates? {
        let location = sample.locationInWindow
        let hitView = event.window?.contentView.flatMap { view in view.hitTest((unsafe view.superview)?.convert(location, from: nil) ?? location) }
        let hitChain: [ObjectIdentifier: Int] =
            hitView.map { hit in Dictionary(uniqueKeysWithValues: sequence(first: hit) { view in unsafe view.superview }.enumerated().map { depth, view in (ObjectIdentifier(view), depth) }) } ?? [:]
        let hits = receivers.values.reversed().compactMap { receiver -> (receiver: Receiver, hitDepth: Int?, zPath: [Int])? in
            switch receiver.view {
            case let view? where view.contains(location):
                let ownerDepth = (unsafe view.superview).flatMap { hitChain[ObjectIdentifier($0)] } ?? hitChain[ObjectIdentifier(view)]
                return (receiver, ownerDepth, Self.zOrderPath(of: view))
            default: return nil
            }
        }
        switch hits.first {
        case nil: return nil
        case _?:
            let targets = hits.sorted { lhs, rhs in Self.isInFront(lhs: (lhs.hitDepth, lhs.zPath), rhs: (rhs.hitDepth, rhs.zPath)) }.map(\.receiver)
            let fallback = sample.timing.stage == .begin && !sample.hasMotion ? hitView.map { NativeRoute(begin: event, responder: $0) } : nil
            return Candidates(onset: sample, receivers: targets, fallback: fallback)
        }
    }

    private static func zOrderPath(of view: NSView) -> [Int] {
        Array(sequence(first: view) { current in unsafe current.superview }.compactMap { current -> Int? in (unsafe current.superview)?.subviews.firstIndex { $0 === current } }.reversed())
    }

    private static func isInFront(lhs: (hitDepth: Int?, zPath: [Int]), rhs: (hitDepth: Int?, zPath: [Int])) -> Bool {
        switch (lhs.hitDepth, rhs.hitDepth) {
        case (let left?, let right?) where left != right: left < right
        case (.some, nil): true
        case (nil, .some): false
        default: zip(lhs.zPath, rhs.zPath).first { left, right in left != right }.map { left, right in left > right } ?? (lhs.zPath.count > rhs.zPath.count)
        }
    }
}

@MainActor private final class WheelReceiver: NSView {
    var onDelivery: (@MainActor (WheelDelivery) -> Bool)?
    var isReceiverEnabled = true { didSet { isReceiverEnabled ? reconcile() : disconnect() } }

    private var wheels: WindowWheels?

    isolated deinit { wheels?.detach(self) }

    override var isFlipped: Bool { true }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch (newWindow, unsafe window) {
        case (nil, .some): disconnect()
        case (let replacement?, let previous?) where replacement !== previous: disconnect()
        default: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcile()
    }

    override func viewDidHide() {
        disconnect()
        super.viewDidHide()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        reconcile()
    }

    func contains(_ locationInWindow: CGPoint) -> Bool { isReceiverEnabled && !isHiddenOrHasHiddenAncestor && bounds.intersection(visibleRect).contains(convert(locationInWindow, from: nil)) }

    func receive(_ sample: WheelEvent, native: NSEvent, at locationInWindow: CGPoint, onset: WheelEvent?) -> Bool {
        onDelivery?(.packet(sample, native: native, location: convert(locationInWindow, from: nil), onset: onset)) ?? false
    }

    func interrupt() { _ = onDelivery?(.interrupted) }

    func disconnect() { wheels.take()?.detach(self) }

    private func reconcile() {
        switch (isReceiverEnabled, unsafe window, isHiddenOrHasHiddenAncestor, wheels) {
        case (true, let window?, false, nil): wheels = WindowWheels.attach(self, in: window)
        case (false, _, _, .some): disconnect()
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onWheelScroll(_ onScroll: @escaping @MainActor (NSEvent, CGPoint) -> Bool) -> some View {
        onRoutedWheel { delivery in
            switch delivery {
            case .packet(_, let native, let location, _): onScroll(native, location)
            case .interrupted: false
            }
        }
    }

    package func onRoutedWheel(_ receive: @escaping @MainActor (WheelDelivery) -> Bool) -> some View { background { WheelInput(receive: receive).allowsHitTesting(false).accessibilityHidden(true) } }

    public func onWheelSteps(of distance: CGFloat, axis: Axis = .vertical, perform: @escaping @MainActor (Int) -> Bool) -> some View {
        modifier(WheelSteps(distance: distance, axis: axis, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WheelInput: NSViewRepresentable {
    let receive: @MainActor (WheelDelivery) -> Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context _: Context) -> WheelReceiver {
        let view = WheelReceiver()
        view.isReceiverEnabled = isEnabled
        return view
    }

    func updateNSView(_ view: WheelReceiver, context _: Context) {
        view.onDelivery = receive
        view.isReceiverEnabled = isEnabled
    }

    static func dismantleNSView(_ view: WheelReceiver, coordinator _: Void) {
        view.disconnect()
        view.onDelivery = nil
    }
}

private struct WheelSteps: ViewModifier {
    let distance: CGFloat
    let axis: Axis
    let perform: @MainActor (Int) -> Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var accumulator: PixelStepAccumulator?
    @State private var impulseAccumulator: PixelStepAccumulator?

    func body(content: Content) -> some View {
        content.onRoutedWheel { delivery in
            switch delivery {
            case .packet(let wheel, _, _, let onset) where isEnabled:
                let sample = WheelSample(wheel, axis: axis, startsSequence: onset != nil)
                switch (sample.isOnAxis, sample.isPrecise, sample.timing.stage) {
                case (_, _, .cancel), (_, _, .momentumCancel):
                    accumulator = nil
                    return false
                case (false, _, _) where sample.startsSequence: return false
                case (_, false, _): return sample.delta != 0 && perform(sample.delta < 0 ? -1 : 1)
                case (_, true, .impulse):
                    impulseAccumulator = impulseAccumulator?.stepSize == distance ? impulseAccumulator : PixelStepAccumulator(stepSize: distance)
                    let count = impulseAccumulator?.accumulate(sample.delta)
                    return count.map { $0 == 0 || perform($0) } ?? false
                default:
                    accumulator = sample.startsSequence || accumulator?.stepSize != distance ? PixelStepAccumulator(stepSize: distance) : accumulator
                    let count = accumulator?.accumulate(sample.delta)
                    switch sample.timing.stage {
                    case .momentumEnd: accumulator = nil
                    default: break
                    }
                    return count.map { $0 == 0 || perform($0) } ?? false
                }
            case .interrupted, .packet:
                accumulator = nil
                return false
            }
        }.onChange(of: isEnabled) { _, enabled in (accumulator, impulseAccumulator) = enabled ? (accumulator, impulseAccumulator) : (nil, nil) }.onDisappear {
            (accumulator, impulseAccumulator) = (nil, nil)
        }
    }
}
