internal import Atomics
internal import CoreGraphics
internal import Foundation
internal import InputMapping
internal import Keyboard
internal import Pointer
internal import Synchronization
internal import Tagged
internal import Trackpad
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated extension MotionInput {
    final class Contacts: Sendable {
        private struct State: Sendable {
            var latest: WindowController.ContactObservation?
            var interval: Duration?
            var fingers = 0
            var first: (level: TrackpadSettings.Click, force: Double)?
            var stage = 0
            var forceTrigger: InputTrigger?
            var forceConsumed = false
            var rest = 0
            var tap: (start: Duration, fingers: Int, pointer: (location: CGPoint, modifiers: Set<Modifier>)?)?
            var gesture: (trigger: InputTrigger, displacement: SIMD2<Double>)?
            var suppressed: WindowController.ContactObservation?

            var frame: MultitouchDevice.Frame? {
                switch latest?.update {
                case .frame(let frame, _): frame
                default: nil
                }
            }

            func reading(at timestamp: Duration) -> Double? {
                switch (latest, interval) {
                case (let sample?, let gap?) where sample.device.supportsForce && gap > .zero && (timestamp - sample.receivedAt).attoseconds.magnitude <= gap.attoseconds.magnitude: frame?.totalForce
                default: nil
                }
            }
        }

        private let state = Mutex(State())
        private let threshold = TouchRecognizer.Configuration().axisLockThreshold
        let live = Atomic(true)
        let wheel = Atomic(false)
        let thumb = Atomic(false)
        let glide = Atomic(false)

        var registration: UUID? { state.withLock { $0.latest?.registrationID } }

        private func source(of event: NormalizedInput) -> UUID? {
            let sample = state.withLock { $0.latest }
            return sample?.senderID == event.instance && sample?.isSenderCurrent == true ? sample?.registrationID : nil
        }

        func clear() { state.withLock { $0 = State() } }

        func suppresses(_ sender: UInt64?, motion: DockSwipe.Motion? = nil, wheel: Bool = false) -> Bool {
            let claim = state.withLock { $0.suppressed }
            switch (claim?.gesture, motion) {
            case (let gesture?, _) where claim?.senderID == sender && claim?.isSenderCurrent == true:
                return switch motion {
                case .horizontal: gesture.gesture == .swipe && gesture.axis == .horizontal
                case .vertical: gesture.gesture == .swipe && gesture.axis == .vertical
                case .pinch: gesture.gesture == .pinch
                case nil: !wheel || gesture.gesture == .swipe
                }
            default: return false
            }
        }

        func click(_ event: NormalizedInput, on unit: Unit, notice: inout Notice?) -> Int? {
            let source = self.source(of: event)
            return state.withLock { current in
                switch current.fingers {
                case let fingers where fingers > 0 && source != nil && source == current.latest?.registrationID:
                    current.tap = nil
                    switch (current.reading(at: event.timestamp), unit.click) {
                    case (let force?, let level?): notice = .click(level, force, nil, event.location)
                    default: ()
                    }
                    return fingers
                default: return nil
                }
            }
        }

        func pressure(_ stage: Int, event: NormalizedInput, on unit: Unit, through router: InputRouter, notice: inout Notice?) -> Bool {
            let source = self.source(of: event)
            var sample = event
            let transition = state.withLock { current -> (trigger: InputTrigger?, consumed: Bool) in
                let consumed = current.forceConsumed
                switch (current.stage, stage) {
                case _ where source == nil || source != current.latest?.registrationID: return (nil, false)
                case (stage, _): return (nil, consumed)
                case (0, 1):
                    current.stage = stage
                    current.tap = nil
                    current.first = unit.click.flatMap { level in current.reading(at: event.timestamp).map { (level, $0) } }
                    return (nil, false)
                case (_, 2) where current.fingers > 0:
                    current.stage = stage
                    current.tap = nil
                    let trigger = InputTrigger.gesture(.force, fingers: current.fingers)
                    current.forceTrigger = trigger
                    switch (current.first.take(), current.reading(at: event.timestamp)) {
                    case (let first?, let second?) where first.level == unit.click: notice = .click(first.level, first.force, second, event.location)
                    default: ()
                    }
                    return (trigger, consumed)
                default:
                    current.stage = stage
                    current.forceConsumed = false
                    current.first = nil
                    return (current.forceTrigger.take(), consumed)
                }
            }
            switch transition.trigger {
            case let trigger?:
                sample.trigger = trigger
                sample.edge = stage == 2 ? .down : .up
                let consumed = router.route(sample) != .pass
                state.withLock { $0.forceConsumed = $0.forceTrigger == trigger && consumed }
                return consumed || transition.consumed
            case nil: return transition.consumed
            }
        }

        // --- [CONTACTS]

        func receive(_ observation: WindowController.ContactObservation, for unit: Unit, through router: InputRouter, timing: InputTiming, reset: () -> Void) {
            let registration = observation.registrationID
            let sender = observation.senderID
            func sample(_ trigger: InputTrigger, _ edge: InputEdge, _ delta: SIMD2<Double> = .zero, at pointer: (location: CGPoint, modifiers: Set<Modifier>)?) -> NormalizedInput {
                NormalizedInput(
                    trigger: trigger, edge: edge, timestamp: observation.receivedAt, device: unit.id.rawValue, modifiers: CGEventFlags(pointer?.modifiers ?? []), delta: delta,
                    location: pointer?.location, instance: sender)
            }
            let effects: (cancel: UUID?, events: [NormalizedInput]) = state.withLock { current in
                let replaced = current.latest.map { $0.registrationID != registration || $0.senderID != sender || $0.device.id != observation.device.id } == true
                switch observation.update {
                case _ where !live.load(ordering: .acquiring): return (nil, [])
                case .cancelled where current.latest?.registrationID != registration: return (nil, [])
                case .cancelled:
                    current = State()
                    return (unit.id.rawValue, [])
                case .frame(let frame, let drift):
                    var events: [NormalizedInput] = []
                    current = replaced ? State() : current
                    let continuous = current.frame.flatMap { frame.motion(since: $0) } != nil
                    current.interval = continuous ? current.latest.map { observation.receivedAt - $0.receivedAt } : nil
                    current.latest = observation
                    current.first = continuous && current.first?.level == unit.click ? current.first : nil
                    let fingers = frame.touchingCount
                    let resting = observation.gesture == nil && drift.map { $0 <= threshold } == true
                    let rest = resting ? fingers : 0
                    switch (current.tap, fingers) {
                    case (let tap?, 0) where observation.gesture == nil && frame.timestamp > tap.start && frame.timestamp - tap.start < timing.tapAlone:
                        events.append(sample(.gesture(.tap, fingers: tap.fingers), .pulse, at: tap.pointer))
                        current.tap = nil
                    case (nil, _) where current.fingers == 0 && rest > 0: current.tap = (frame.timestamp, fingers, observation.pointer)
                    case (let tap?, _) where rest > 0 && (continuous || fingers != current.fingers) && frame.timestamp >= tap.start: current.tap = (tap.start, max(tap.fingers, rest), tap.pointer)
                    default: current.tap = nil
                    }
                    current.fingers = fingers
                    switch current.forceTrigger {
                    case let trigger? where !continuous:
                        events.append(sample(trigger, fingers == 0 ? .up : .cancel, at: observation.pointer))
                        current.forceTrigger = nil
                        current.forceConsumed = false
                    default: break
                    }
                    current.stage = fingers == 0 ? 0 : current.stage
                    switch (current.rest, rest) {
                    case (let prior, let next) where prior != next || (prior > 0 && !continuous):
                        let changes: [(Int, InputEdge)] = [(prior, .up), (next, .down)]
                        events.append(contentsOf: changes.lazy.filter { $0.0 > 0 }.map { count, edge in sample(.gesture(.rest, fingers: count), edge, at: observation.pointer) })
                        current.rest = next
                    default: ()
                    }
                    switch observation.gesture {
                    case let physical?:
                        let displacement: SIMD2<Double> =
                            switch physical.gesture {
                            case .swipe: SIMD2(Double(physical.translation.dx), Double(physical.translation.dy))
                            case .pinch: SIMD2(physical.scale - 1, 0)
                            case .rotation: SIMD2(physical.rotation ?? 0, 0)
                            }
                        switch (physical.phase, current.gesture) {
                        case (.began, _):
                            let trigger = physical.trigger
                            current.gesture = (trigger, displacement)
                            events.append(sample(trigger, .down, displacement, at: observation.pointer))
                        case (.changed, let held?):
                            current.gesture = (held.trigger, displacement)
                            events.append(sample(held.trigger, .change, displacement - held.displacement, at: observation.pointer))
                        case (.ended, let held?), (.cancelled, let held?):
                            events.append(sample(held.trigger, physical.phase == .ended ? .up : .cancel, at: observation.pointer))
                            current.gesture = nil
                            current.suppressed = nil
                        default: ()
                        }
                    case nil: ()
                    }
                    return (replaced ? unit.id.rawValue : nil, events)
                }
            }
            switch effects.cancel {
            case let device?:
                reset()
                router.cancel(device: device)
            case nil: ()
            }
            effects.events.forEach { input in
                let decision: InputRouteDecision = router.route(input)
                switch observation.gesture {
                case let gesture? where gesture.phase == .began && decision != .pass && input.trigger == gesture.trigger:
                    state.withLock { current in current.suppressed = current.latest?.registrationID == registration && current.gesture?.trigger == input.trigger ? observation : nil }
                default: ()
                }
            }
        }
    }

    func observe(_ observation: WindowController.ContactObservation) {
        let epoch = generation.load(ordering: .acquiring)
        let routes = routes.load(ordering: .acquiring)
        let owner: Unit? =
            switch observation.update {
            case .cancelled: routes?.devices.values.first { $0.contacts.registration == observation.registrationID }
            case .frame: observation.isSenderCurrent ? observation.senderID.flatMap { routes?.units[$0] } : nil
            }
        switch (routes, owner ?? routes?.pads[observation.device.id]) {
        case (let routes?, let unit?) where unit.contacts.live.load(ordering: .acquiring):
            owner?.contacts.receive(observation, for: unit, through: routes.router, timing: routes.timing) { reset(unit.id, senders: unit.senders) }
            switch observations.continuation.yield((epoch, unit, observation)) {
            case .dropped: cancel()
            default: break
            }
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TouchRecognizer.Event {
    fileprivate nonisolated var trigger: InputTrigger {
        let kind: ContactGesture =
            switch gesture {
            case .rotation: (rotation ?? 0) < 0 ? .clockwise : .counterclockwise
            case .pinch: scale < 1 ? .pinchIn : .pinchOut
            case .swipe where axis == .horizontal: translation.dx < 0 ? .swipeLeft : .swipeRight
            case .swipe: translation.dy < 0 ? .swipeDown : .swipeUp
            }
        return .gesture(kind, fingers: fingerCount)
    }
}
