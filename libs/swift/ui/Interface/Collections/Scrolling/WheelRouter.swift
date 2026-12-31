public import AppKit
internal import CasePaths
internal import CoreGraphics
internal import Foundation
package import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

package enum WheelDelivery {
    case packet(WheelEvent, native: NSEvent, location: CGPoint, onset: WheelEvent?)
    case interrupted
}

@MainActor private final class WheelTarget {
    struct Input {
        var receive: (@MainActor (WheelDelivery) -> Bool)?
        var magnify: (@MainActor (CGPoint) -> Bool)?
        var onDetach: (@MainActor () -> Void)?
    }

    let router: WheelRouter
    private(set) weak var view: NSView?
    var input: Input

    init(_ view: NSView, in window: NSWindow, input: Input) {
        router = .routing(window)
        (self.view, self.input) = (view, input)
    }

    func view(at locationInWindow: CGPoint) -> NSView? {
        view?.reachable(in: router.window).flatMap { view in view.bounds.intersection(view.visibleRect).contains(view.convert(locationInWindow, from: nil)) ? view : nil }
    }

    func receives(_ packet: WheelEvent, native: NSEvent, at locationInWindow: CGPoint, onset: WheelEvent? = nil) -> Bool {
        view?.reachable(in: router.window).flatMap { view in input.receive?(.packet(packet, native: native, location: view.convert(locationInWindow, from: nil), onset: onset)) } ?? false
    }

    func magnifies(at locationInWindow: CGPoint) -> Bool { view?.reachable(in: router.window).flatMap { view in input.magnify?(view.convert(locationInWindow, from: nil)) } ?? false }

    func interrupt() { _ = input.receive?(.interrupted) }

    func detach() { router.detach(self) }
}

@MainActor private final class NativeRoute {
    private weak var responder: NSView?
    private var begin: NSEvent?

    init(begin: NSEvent, responder: NSView) { (self.begin, self.responder) = (begin, responder) }

    func deliver(_ event: NSEvent) {
        switch begin.take() {
        case let onset?: responder?.reachable(in: event.window)?.scrollWheel(with: onset)
        case nil: break
        }
        responder?.reachable(in: event.window)?.scrollWheel(with: event)
    }

    func cancel() { responder = nil }
}

private struct WheelCandidates {
    let onset: WheelEvent
    let targets: [WheelTarget]
    let fallback: NativeRoute?
}

@CasePathable @dynamicMemberLookup private enum WheelDestination {
    case undecided(WheelCandidates)
    case target(WheelTarget)
    case native(NativeRoute)
    case passthrough
    case detached

    @MainActor func interrupt() {
        switch self {
        case .target(let target): target.interrupt()
        case .native(let route): route.cancel()
        case .undecided, .passthrough, .detached: break
        }
    }
}

@MainActor private final class WheelRoute {
    let capture: WheelCapture<WheelDestination>
    private let router: WheelRouter
    private var wake: Task<Void, any Error>?

    init(_ capture: WheelCapture<WheelDestination>, in router: WheelRouter) {
        (self.capture, self.router) = (capture, router)
        let deadline = capture.handoffDeadline()
        wake =
            capture.phase == .handoff
            ? Task { [weak self] in
                let clock = SuspendingClock()
                try await clock.sleep(until: max(clock.systemEpoch.advanced(by: deadline), clock.now).advanced(by: clock.minimumResolution))
                self?.expire()
            } : nil
    }

    isolated deinit { wake?.cancel() }

    func handed(to owner: WheelDestination) -> WheelRoute { WheelRoute(capture.map { _ in owner }, in: router) }

    private func expire() { router.retire(self) }
}

@MainActor private final class WheelRouter {
    private static let windows = WindowRegistry<WheelRouter>()
    private static var shared = SharedInstance<EventMonitor>()

    private(set) weak var window: NSWindow?
    private let monitor: EventMonitor
    private var observation: WindowObservation?
    private var targets: [WheelTarget] = []
    private var route: WheelRoute?

    private init(window: NSWindow) {
        self.window = window
        monitor = Self.shared.value { EventMonitor.local(matching: [.scrollWheel, .smartMagnify]) { event in event.window.map { window in Self.consumes(event, in: window) } == true ? nil : event } }
        observation = WindowObservation(for: window, onInterruption: { [weak self] _ in self?.interrupt() })
    }

    // --- [REGISTRATION]

    static func routing(_ window: NSWindow) -> WheelRouter { windows.value(for: window, creating: Self.init(window:)) }

    func attach(_ target: WheelTarget) { targets.append(target) }

    func detach(_ target: WheelTarget) {
        targets.removeAll { $0 === target }
        let owned = route?.capture.owner.target === target ? route : nil
        route = owned?.handed(to: .detached) ?? route
        target.input.onDetach?()
        owned?.capture.owner.interrupt()
    }

    func retire(_ lapsed: WheelRoute) {
        switch route {
        case let current? where current === lapsed: interrupt()
        default: break
        }
    }

    private func interrupt() { route.take()?.capture.owner.interrupt() }

    // --- [ROUTING]

    private static func consumes(_ event: NSEvent, in window: NSWindow) -> Bool {
        switch windows[window] {
        case let router? where window.isBlockedByModalInput:
            router.interrupt()
            return false
        case let router?: return router.handles(event)
        case nil: return false
        }
    }

    private func handles(_ event: NSEvent) -> Bool {
        switch event.type {
        case .smartMagnify: targets(under: event.hitView, at: event.locationInWindow).contains { target in target.magnifies(at: event.locationInWindow) }
        case .scrollWheel: WheelEvent(event).map { packet in handles(event, packet) } ?? false
        default: false
        }
    }

    private func handles(_ event: NSEvent, _ packet: WheelEvent) -> Bool {
        let timing = packet.timing
        let retired = timing.stage == .gesture(.began) || route?.capture.isExpired(at: timing.timestamp) == true ? route.take() : nil
        retired?.capture.owner.interrupt()
        switch (timing.stage, retired, route) {
        case (_, .some, .some): return true
        case (.impulse, _, _): return candidates(for: event, packet).targets.contains { target in target.receives(packet, native: event, at: packet.locationInWindow, onset: packet) }
        default: return advances(event, packet)
        }
    }

    private func advances(_ event: NSEvent, _ packet: WheelEvent) -> Bool {
        let stage = packet.timing.stage
        let step = packet.timing.route(route?.capture) { _ in
            let hit = candidates(for: event, packet)
            return stage != .gesture(.began) && !packet.hasMotion ? nil : hit.targets.isEmpty ? .passthrough : .undecided(hit)
        }
        route = step.owner == nil ? route : step.capture.map { capture in WheelRoute(capture, in: self) }
        switch (step.owner, stage) {
        case (.undecided?, .gesture(.began)) where !packet.hasMotion, (.undecided?, .gesture(.changed)) where !packet.hasMotion: return true
        case (.undecided(let hit)?, .gesture(.began)), (.undecided(let hit)?, .gesture(.changed)): return settles(hit, among: hit.targets, event, packet)
        case (.undecided(let hit)?, _): return settles(hit, among: [], event, packet)
        case (.target(let target)?, _):
            _ = target.receives(packet, native: event, at: packet.locationInWindow)
            return true
        case (.native(let native)?, _):
            native.deliver(event)
            return true
        case (.detached?, _): return true
        case (nil, .gesture), (nil, .momentum): return route.map { !$0.capture.owner.is(\.passthrough) } ?? false
        case (.passthrough?, _), (nil, _): return false
        }
    }

    private func settles(_ hit: WheelCandidates, among offered: [WheelTarget], _ event: NSEvent, _ packet: WheelEvent) -> Bool {
        let attempt = route
        let winner = offered.first { target in route === attempt && isAttached(target) && target.receives(packet, native: event, at: hit.onset.locationInWindow, onset: hit.onset) }
        switch (winner, route === attempt) {
        case (nil, true):
            route = attempt?.handed(to: hit.fallback.map(WheelDestination.native) ?? .passthrough)
            hit.fallback?.deliver(event)
            return hit.fallback != nil
        case (let target?, true) where isAttached(target): route = attempt?.handed(to: .target(target))
        case (let target?, let isCurrent) where route?.capture.owner.target !== target:
            route = isCurrent ? attempt?.handed(to: .detached) : route
            target.interrupt()
        default: break
        }
        return true
    }

    // --- [HIT_TESTING]

    private func isAttached(_ target: WheelTarget) -> Bool { targets.contains { $0 === target } }

    private func candidates(for event: NSEvent, _ packet: WheelEvent) -> WheelCandidates {
        let hitView = event.hitView
        let fallback = packet.timing.stage == .gesture(.began) && !packet.hasMotion ? hitView.map { view in NativeRoute(begin: event, responder: view) } : nil
        return WheelCandidates(onset: packet, targets: targets(under: hitView, at: packet.locationInWindow).filter { target in target.input.receive != nil }, fallback: fallback)
    }

    private func targets(under hitView: NSView?, at location: CGPoint) -> [WheelTarget] {
        let chain = hitView.map { view in Array(view.ancestry) } ?? []
        let hits = targets.reversed().compactMap { target in
            target.view(at: location).map { view in
                let depth = chain.firstIndex { ancestor in ancestor === (unsafe view.superview) } ?? chain.firstIndex(of: view) ?? .max
                let stacking = view.ancestry.compactMap { ancestor in (unsafe ancestor.superview)?.subviews.firstIndex(of: ancestor) }
                return (target: target, depth: depth, stacking: Array(stacking.reversed()))
            }
        }
        return hits.sorted { lhs, rhs in lhs.depth == rhs.depth ? rhs.stacking.lexicographicallyPrecedes(lhs.stacking) : lhs.depth < rhs.depth }.map(\.target)
    }
}

@MainActor private final class WheelAttachment {
    private var target: WheelTarget?

    isolated deinit { target?.detach() }

    func follow(_ view: NSView, in window: NSWindow?, input: WheelTarget.Input) {
        switch (target, window) {
        case (let current?, let window?) where current.view === view && current.router.window === window: current.input = input
        case (let current?, nil) where current.view != nil && current.view !== view: break
        default:
            let departing = target
            let next = window.map { window in WheelTarget(view, in: window, input: input) }
            target = next
            departing?.detach()
            (target === next ? next : nil).map { $0.router.attach($0) }
        }
    }
}

private struct WheelInput: ViewModifier {
    let input: WheelTarget.Input

    @Environment(\.isEnabled) private var isEnabled

    @State private var attachment = WheelAttachment()

    func body(content: Content) -> some View { content.windowAnchor { [attachment, input, isEnabled] view, window in attachment.follow(view, in: isEnabled ? window : nil, input: input) } }
}

private struct WheelSteps: ViewModifier {
    private final class Residue {
        var gesture: PixelStepAccumulator?
        var impulse: PixelStepAccumulator?

        func clear() { (gesture, impulse) = (nil, nil) }
    }

    let distance: CGFloat
    let axis: Axis
    let perform: @MainActor (Int) -> Bool

    @State private var residue = Residue()

    func body(content: Content) -> some View {
        content.modifier(WheelInput(input: WheelTarget.Input(receive: receive, onDetach: { [residue] in residue.clear() }))).onChange(of: axis) { residue.clear() }
    }

    private func receive(_ delivery: WheelDelivery) -> Bool {
        switch delivery {
        case .packet(let packet, _, _, let onset) where !packet.timing.phase.contains(.cancelled): return advance(WheelSample(packet, axis: axis, startsSequence: onset != nil))
        case .interrupted, .packet:
            residue.gesture = nil
            return false
        }
    }

    private func advance(_ sample: WheelSample) -> Bool {
        let isImpulse = sample.timing.stage == .impulse
        let slot = isImpulse ? \Residue.impulse : \.gesture
        let held = sample.startsSequence && !isImpulse ? nil : residue[keyPath: slot]
        var steps = held?.stepSize == distance ? held : PixelStepAccumulator(stepSize: distance)
        let count: Int? =
            switch (sample.isPrecise, sample.delta) {
            case (_, _) where sample.delta == 0 || !sample.delta.isFinite || sample.startsSequence && !sample.isOnAxis: nil
            case (true, let delta): steps?.accumulate(delta)
            case (false, let delta): delta < 0 ? -1 : 1
            }
        residue[keyPath: slot] = sample.isPrecise && sample.timing.stage != .momentum(.ended) ? steps : nil
        return count.map { $0 == 0 || perform($0) } ?? false
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onWheelScroll(onInterruption: (@MainActor () -> Void)? = nil, _ onScroll: @escaping @MainActor (NSEvent, CGPoint) -> Bool) -> some View {
        onRoutedWheel { delivery in
            switch delivery {
            case .packet(_, let native, let location, _): return onScroll(native, location)
            case .interrupted:
                onInterruption?()
                return false
            }
        }
    }

    public func onSmartMagnify(_ perform: @escaping @MainActor (_ location: CGPoint) -> Bool) -> some View { modifier(WheelInput(input: WheelTarget.Input(magnify: perform))) }

    public func onWheelSteps(of distance: CGFloat, axis: Axis = .vertical, perform: @escaping @MainActor (Int) -> Bool) -> some View {
        modifier(WheelSteps(distance: distance, axis: axis, perform: perform))
    }

    package func onRoutedWheel(_ receive: @escaping @MainActor (WheelDelivery) -> Bool) -> some View { modifier(WheelInput(input: WheelTarget.Input(receive: receive))) }
}

extension NSEvent { @MainActor var hitView: NSView? { window?.contentView.flatMap { view in view.hitTest((unsafe view.superview)?.convert(locationInWindow, from: nil) ?? locationInWindow) } } }

extension NSView {
    fileprivate var ancestry: some Sequence<NSView> { sequence(first: self) { view in unsafe view.superview } }

    fileprivate func reachable(in window: NSWindow?) -> NSView? { (unsafe self.window) === window && window?.isBlockedByModalInput == false && !isHiddenOrHasHiddenAncestor ? self : nil }
}
