public import AppKit
internal import CasePaths
internal import CoreGraphics
public import Foundation
internal import OrderedCollections
package import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelSample: Equatable, Sendable {
    public let delta: CGFloat
    public let isPrecise: Bool
    public let isOnAxis: Bool
    public let startsSequence: Bool

    let timing: WheelEvent.Timing

    public init(delta: CGFloat, isPrecise: Bool, isOnAxis: Bool = true, phase: NSEvent.Phase = [], isMomentum: Bool = false, timestamp: TimeInterval = 0) {
        self.delta = delta
        self.isPrecise = isPrecise
        self.isOnAxis = isOnAxis
        timing = WheelEvent.Timing(direct: isMomentum ? [] : phase, timestamp: timestamp, momentum: isMomentum ? phase : [])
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

    public var phase: NSEvent.Phase { timing.phase }
    public var isMomentum: Bool { timing.isMomentum }
    public var timestamp: TimeInterval { timing.timestamp }
}

public struct WheelSequence<Position: Equatable>: Equatable {
    private var capture: WheelCapture<Position?>?

    public static var idle: Self { Self() }
    public static var handoffDelay: Duration { WheelRoutingPolicy().momentumHandoff }

    public var pendingSnap: Self? { capture?.phase == .handoff ? self : nil }
    public var pendingPosition: Position? { capture?.owner }
    public var withoutPosition: Self { Self(capture: capture?.map { _ in nil }) }

    var isDirect: Bool { capture?.phase == .gesture }

    public func rejectingWrite(for sample: WheelSample, committed: Bool) -> Self { sample.startsSequence && !committed ? .idle : withoutPosition }

    public func receiving(_ sample: WheelSample, position: Position, advance: (Position) -> Position?, finalize: (Position) -> Position) -> (sequence: Self, position: Position, consumed: Bool)? {
        let hasDelta = sample.delta.isFinite && sample.delta != 0
        let routed = sample.timing.route(capture) { _ in sample.isOnAxis && hasDelta ? advance(position).map(Optional.some) : nil }
        let ownsPosition = pendingPosition == position
        switch (routed.startsSequence, routed.owner) {
        case (true, .some(let proposed?)) where sample.timing.stage == .impulse:
            let next = finalize(proposed)
            return next == position ? nil : (Self(capture: routed.capture?.map { _ in nil }), next, true)
        case (true, .some(let proposed?)): return (Self(capture: routed.capture), proposed, true)
        case (false, .some):
            let next = ownsPosition && hasDelta && !sample.phase.contains(.cancelled) ? advance(position) ?? position : position
            let continued = routed.capture?.map { _ in ownsPosition ? next : nil }
            return (Self(capture: continued), ownsPosition && continued == nil ? finalize(next) : next, true)
        case (_, nil) where capture != nil && routed.capture == nil: return (.idle, ownsPosition ? finalize(position) : position, false)
        case (true, .some(nil)), (_, nil): return nil
        }
    }
}

extension WheelSequence: Sendable where Position: Sendable {}

package enum WheelDelivery {
    case packet(WheelEvent, native: NSEvent, location: CGPoint, onset: WheelEvent?)
    case interrupted
}

@MainActor private final class WindowWheels {
    fileprivate final class Receiver {
        weak var view: WheelReceiver?
        init(_ view: WheelReceiver) { self.view = view }
    }

    @MainActor fileprivate final class NativeRoute {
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

    @CasePathable @dynamicMemberLookup fileprivate enum Destination {
        case receiver(Receiver)
        case native(NativeRoute)
        case detached
    }

    private struct Candidates {
        let onset: WheelEvent
        let receivers: [Receiver]
        let fallback: NativeRoute?
    }

    private static let windows = NSMapTable<NSWindow, WindowWheels>.weakToWeakObjects()
    private static var scrolling: WindowWheels?
    private static let monitor = EventMonitor.local(matching: [.scrollWheel, .smartMagnify]) { event in event.window.flatMap(windows.object(forKey:))?.handles(event) == true ? nil : event }

    private var receivers: OrderedDictionary<ObjectIdentifier, Receiver> = [:]
    private var capture: WheelCapture<Destination>?
    private var awaitingDirection: Candidates?
    private var observation: WindowObservation?

    private init(window: NSWindow) {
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
        switch (receiver, capture?.owner) {
        case (let removed?, .receiver(let active)) where removed === active:
            capture = capture?.map { _ in .detached }
            view.interrupt()
        default: break
        }
    }

    // --- [ROUTING]

    private func handles(_ event: NSEvent) -> Bool {
        switch event.type {
        case .smartMagnify: receivers(under: hitView(of: event), at: event.locationInWindow).contains { receiver in receiver.view?.magnify(at: event.locationInWindow) == true }
        default: WheelEvent(event).map { sample in sample.timing.timestamp.isFinite && handles(event, sample: sample) } ?? false
        }
    }

    private func handles(_ event: NSEvent, sample: WheelEvent) -> Bool {
        defer { Self.scrolling = capture == nil && awaitingDirection == nil ? nil : self }
        let timing = sample.timing
        let location = sample.locationInWindow
        let pending = awaitingDirection
        let candidates: Candidates? =
            switch timing.stage {
            case .impulse, .gesture(.began): self.candidates(for: event, sample: sample)
            case .gesture(.changed): pending
            default: nil
            }
        awaitingDirection =
            switch timing.stage {
            case .gesture(.began) where candidates?.fallback != nil: candidates
            case .impulse, .preview, .ignored: awaitingDirection
            case .gesture(.changed) where !sample.hasMotion: awaitingDirection
            default: nil
            }

        let transition = timing.route(capture) { replaced in
            replaced?.receiver?.view?.interrupt()
            return sample.hasMotion
                ? candidates.flatMap { hit in
                    let receiver = hit.receivers.first { $0.view?.receive(sample, native: event, at: hit.onset.locationInWindow, onset: hit.onset) == true }
                    return receiver.map(Destination.receiver) ?? hit.fallback.map(Destination.native)
                } : nil
        }
        capture = transition.capture
        switch (timing.stage, transition.startsSequence, transition.owner) {
        case (_, true, .receiver): return true
        case (_, false, .receiver(let receiver)):
            _ = receiver.view?.receive(sample, native: event, at: location, onset: nil)
            return true
        case (_, _, .native(let route)):
            route.deliver(event)
            return true
        case (_, _, .detached): return true
        case (.gesture(.ended), _, nil), (.gesture(.cancelled), _, nil):
            pending?.fallback?.deliver(event)
            return pending?.fallback != nil
        case (.gesture(.began), _, nil), (.gesture(.changed), _, nil): return awaitingDirection?.fallback != nil
        default: return false
        }
    }

    private func candidates(for event: NSEvent, sample: WheelEvent) -> Candidates? {
        let hitView = hitView(of: event)
        let targets = receivers(under: hitView, at: sample.locationInWindow).filter { receiver in receiver.view?.onDelivery != nil }
        let fallback = sample.timing.stage == .gesture(.began) && !sample.hasMotion ? hitView.map { NativeRoute(begin: event, responder: $0) } : nil
        return targets.isEmpty ? nil : Candidates(onset: sample, receivers: targets, fallback: fallback)
    }

    private func hitView(of event: NSEvent) -> NSView? {
        event.window?.contentView.flatMap { view in view.hitTest((unsafe view.superview)?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow) }
    }

    private func receivers(under hitView: NSView?, at location: CGPoint) -> [Receiver] {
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
        return hits.sorted { lhs, rhs in Self.isInFront(lhs: (lhs.hitDepth, lhs.zPath), rhs: (rhs.hitDepth, rhs.zPath)) }.map(\.receiver)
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

    private func interrupt() {
        let interrupted = capture.take()
        awaitingDirection = nil
        interrupted?.owner.receiver?.view?.interrupt()
        Self.scrolling = Self.scrolling === self ? nil : Self.scrolling
    }
}

private final class WheelReceiver: NSView {
    var onDelivery: (@MainActor (WheelDelivery) -> Bool)?
    var onSmartMagnify: (@MainActor (CGPoint) -> Bool)?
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

    func magnify(at locationInWindow: CGPoint) -> Bool { onSmartMagnify?(convert(locationInWindow, from: nil)) ?? false }

    func interrupt() { _ = onDelivery?(.interrupted) }

    private func reconcile() {
        switch (isReceiverEnabled, unsafe window, isHiddenOrHasHiddenAncestor, wheels) {
        case (true, let window?, false, nil): wheels = WindowWheels.attach(self, in: window)
        case (false, _, _, .some): disconnect()
        default: break
        }
    }

    func disconnect() { wheels.take()?.detach(self) }
}

private struct WheelInput: NSViewRepresentable {
    var receive: (@MainActor (WheelDelivery) -> Bool)?
    var magnify: (@MainActor (CGPoint) -> Bool)?
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context _: Context) -> WheelReceiver {
        let view = WheelReceiver()
        view.isReceiverEnabled = isEnabled
        return view
    }

    func updateNSView(_ view: WheelReceiver, context _: Context) {
        view.onDelivery = receive
        view.onSmartMagnify = magnify
        view.isReceiverEnabled = isEnabled
    }

    static func dismantleNSView(_ view: WheelReceiver, coordinator _: Void) {
        view.disconnect()
        view.onDelivery = nil
        view.onSmartMagnify = nil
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
                case (_, _, .gesture(.cancelled)), (_, _, .momentum(.cancelled)):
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
                    case .momentum(.ended): accumulator = nil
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

    public func onSmartMagnify(_ perform: @escaping @MainActor (_ location: CGPoint) -> Bool) -> some View {
        background { WheelInput(magnify: perform).allowsHitTesting(false).accessibilityHidden(true) }
    }

    public func onWheelSteps(of distance: CGFloat, axis: Axis = .vertical, perform: @escaping @MainActor (Int) -> Bool) -> some View {
        modifier(WheelSteps(distance: distance, axis: axis, perform: perform))
    }
}
