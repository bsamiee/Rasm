internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import DequeModule
public import Desktop
internal import Dispatch
internal import Encoding
public import Foundation
internal import HIDDevices
public import Keyboard
internal import MemberwiseInit
internal import Pointer
internal import Synchronization
public import Trackpad
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

extension WindowController {
    public struct ContactObservation: Sendable {
        public enum Update: Sendable {
            case frame(MultitouchDevice.Frame, isResting: Bool)
            case cancelled(TouchRecognizer.Cancellation)
        }

        public let device: MultitouchDevice
        public let registrationID: UUID
        public let senderID: UInt64?
        public let receivedAt: Duration
        public let pointer: (location: CGPoint, modifiers: Set<Modifier>)?
        public let gesture: TouchRecognizer.Event?
        public let update: Update
        fileprivate weak var association: MultitouchRecognizer.Association?

        public var isSenderCurrent: Bool { association?.isCurrent == true }

        public func matches(_ sender: UInt64?) -> Bool { sender != nil && senderID == sender && isSenderCurrent }

        fileprivate func send(to observe: (@Sendable (Self) -> Void)?) { observe?(self) }
    }
}

public enum GestureActivationRegion: Codable, Hashable, Sendable {
    case edge(Direction, extent: Double)
    case anywhere
    case titlebar(height: Double = Double(DragMonitorPolicy.default.titlebarHeight))
    case titleElement(height: Double = Double(DragMonitorPolicy.default.titlebarHeight))

    func contains(_ point: CGPoint, in frame: CGRect) -> Bool {
        switch self {
        case .anywhere: true
        case .edge(let edge, let extent): (0...max(0, extent)).contains(edge.distance(from: point, to: frame))
        case .titlebar(let height), .titleElement(let height): (0...max(0, height)).contains(Direction.up.distance(from: point, to: frame))
        }
    }
}

@MemberwiseInit(.public) public struct MultitouchPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var recognition: TouchRecognizer.Configuration = .init()
    public var maximumPinchSteps = 32
    public var haptic: MultitouchDevice.Haptic? = .alignment
    public enum Devices: Codable, Equatable, Sendable {
        case all
        case builtIn
        case external
        case ids(Set<MultitouchDevice.ID>)

        fileprivate func contains(_ device: MultitouchDevice) -> Bool {
            switch self {
            case .all: true
            case .builtIn: device.isBuiltIn
            case .external: !device.isBuiltIn
            case .ids(let ids): ids.contains(device.id)
            }
        }
    }

    public var devices: Devices = .all
    public var activationRegions: [Int: GestureActivationRegion] = [:]

    mutating func clamp() {
        maximumPinchSteps = min(max(1, maximumPinchSteps), Int.max / 4)
        recognition = recognition.normalized
    }
}

struct MultitouchClient: Sendable {
    var attachedDevices: @Sendable () throws(TrackpadError) -> [MultitouchDevice] = { () throws(TrackpadError) in throw .unavailable }

    var startDevice:
        @Sendable (MultitouchDevice, @escaping @Sendable (Duration) -> @Sendable (MultitouchDevice.Frame?) -> Void) throws(WindowControlError) -> (senderID: UInt64?, close: @Sendable () -> Void) = {
            _, _ throws(WindowControlError) in throw .trackpad(.unavailable)
        }

    var schedule: @Sendable (@escaping @Sendable () -> Void) -> Void = { work in work() }
    var actuateHaptic: @Sendable (MultitouchDevice.Haptic, MultitouchDevice, @escaping @Sendable () -> Bool) -> Void = { _, _, _ in }
    var lookup: @Sendable (TrackpadGestureEvent.Origin, @escaping @Sendable (Bool) -> Void) -> Task<Void, Never>? = { _, answer in Task { answer(false) } }
    var uptime: @Sendable () -> Duration = EventTapClient.live.uptime
    var pointer: @Sendable () -> (location: CGPoint, modifiers: Set<Modifier>)? = { nil }

    static func live(capacity: Int, confirming confirms: @escaping @Sendable (TrackpadGestureEvent.Origin) async -> Bool) -> Self {
        Self(
            attachedDevices: MultitouchDevice.attached,
            startDevice: { device, makeReceiver throws(WindowControlError) in
                let intake = InputBuffer<(MultitouchDevice.Frame, Duration)>(capacity: capacity)
                intake.start { sample in makeReceiver(sample?.1 ?? EventTapClient.live.uptime())(sample?.0) }
                let subscription = try WindowControlError.catching { try device.subscribe(onGap: intake.interrupt) { frame in intake.submit((frame, EventTapClient.live.uptime())) } }
                return (subscription.senderID, subscription.cancel)
            }, schedule: { work in DispatchQueue.global().async(execute: work) },
            actuateHaptic: { haptic, device, isCurrent in
                do throws(TrackpadError) {
                    let outcome = try device.actuate(haptic)
                    let wanted = isCurrent() ? outcome : .actuated
                    Task { @MainActor in wanted.performFallback() }
                    Logger().debug("Trackpad feedback: \(String(describing: outcome))")
                } catch { Logger().error("Trackpad feedback failed: \(error.localizedDescription)") }
            }, lookup: { origin, answer in Task { answer(await confirms(origin)) } }, pointer: { CGEvent(source: nil).map { event in (event.location, event.flags.modifiers) } })
    }
}

struct GestureClaim: Sendable {
    let tracking: UUID?
    let terminal: TrackpadGestureEvent?
}

final class MultitouchRecognizer: Sendable {
    enum Availability: Sendable {
        case offline
        case contacts
        case gestures
    }

    fileprivate final class Association: Sendable {
        let sender: GestureSender
        let watch: DeviceWatch?
        let valid = Atomic(true)

        init(_ sender: GestureSender, watch: DeviceWatch?) { (self.sender, self.watch) = (sender, watch) }

        var isCurrent: Bool { watch?.isCurrent != false && valid.load(ordering: .acquiring) }
    }

    private struct Reading: Sendable {
        let device: MultitouchDevice
        let registrationID: UUID
        let generation: UInt64
        let receivedAt: Duration
        let policy: MultitouchPolicy
        let projection: TrackpadGestureEvent.Projection
        let sender: GestureSender?
        let inputRevision: UInt64
        let recognizes: Bool
        var pointer: (location: CGPoint, modifiers: Set<Modifier>)?
    }

    private enum PendingEvent: Sendable {
        case sample(MultitouchDevice.Frame, Reading)
        case answer(UUID, Bool)
    }

    private enum Work: Sendable {
        case sample(MultitouchDevice.Frame, Reading, Contact)
        case gap(Outcome)
        case cancellation(WindowController.ContactObservation)
    }

    private struct InitialContact: Sendable {
        let id = UUID()
        let origin: TrackpadGestureEvent.Origin
        let reading: Reading
        var isConfirmed: Bool?

        init?(_ contacts: [MultitouchContact], at reading: Reading) {
            let region = reading.policy.activationRegions[contacts.count] ?? .anywhere
            switch reading.pointer.flatMap({ pointer in reading.projection.origin(at: pointer.location, modifiers: pointer.modifiers, region: region) }) {
            case let origin?: (self.origin, self.reading, isConfirmed) = (origin, reading, region == .anywhere ? true : nil)
            case nil: return nil
            }
        }

        mutating func confirm(_ answer: Bool, for id: UUID) { isConfirmed = id == self.id ? isConfirmed ?? answer : isConfirmed }

        func lookUp(for device: UInt64, on owner: MultitouchRecognizer) {
            let lookup = owner.client.lookup(origin) { [weak owner, id] answer in owner?.answer(answer, for: id, on: device) }
            owner.delivery.registry.withLock { registry -> Task<Void, Never>? in
                let isAwaited = registry.streams[device]?.awaits(id) == true
                let prior = registry.streams[device]?.lookup
                registry.streams[device]?.lookup = isAwaited ? lookup : prior
                return isAwaited ? prior : lookup
            }?.cancel()
        }

        func remainsEligible(in projection: TrackpadGestureEvent.Projection) -> Bool {
            projection.admits && projection.radialInvocation == reading.projection.radialInvocation && (origin.region == .anywhere || projection.accepts(origin))
        }

        func session(for event: TouchRecognizer.Event, at current: Reading, revision: UInt64) -> TrackpadGestureEvent.Session? {
            let admits = isConfirmed == true && current.projection.admits && reading.inputRevision == current.inputRevision
            let decision = admits ? reading.projection.decision(for: event, at: origin) : nil
            return decision.flatMap { decision in
                current.projection.accepts(decision)
                    ? TrackpadGestureEvent.Session(
                        id: UUID(), registrationID: current.registrationID, sender: reading.sender == current.sender ? current.sender : nil, inputRevision: current.inputRevision,
                        recognitionRevision: revision, onset: reading.receivedAt, threshold: current.receivedAt, decision: decision) : nil
            }
        }
    }

    private struct Contact: Sendable {
        let registrationID = UUID()
        var recognizer: TouchRecognizer
        var revision: UInt64 = 0
        var initialContact: InitialContact?
        var gesture: (session: TrackpadGestureEvent.Session, step: Int)?
        var terminal: TrackpadGestureEvent?

        mutating func receive(_ frame: MultitouchDevice.Frame, reading: Reading) -> TrackpadGestureEvent? {
            var initialContact = initialContact
            var opened: TrackpadGestureEvent.Session?
            let event = recognizer.process(
                frame,
                allowsStart: { contacts in
                    initialContact = InitialContact(contacts, at: reading)
                    return initialContact != nil
                },
                admitting: { [revision] event in
                    opened = initialContact?.session(for: event, at: reading, revision: revision)
                    return opened != nil
                })
            self.initialContact = opened == nil && recognizer.isTracking ? initialContact : nil
            gesture = opened.map { session in (session, 0) } ?? gesture
            return event.flatMap { event in report(event, at: reading.receivedAt, using: reading.policy) }
        }

        func accepts(_ projection: TrackpadGestureEvent.Projection) -> Bool { gesture.map { projection.accepts($0.session.decision) } ?? initialContact?.remainsEligible(in: projection) ?? true }

        mutating func cancelAdmission(at now: Duration) -> TrackpadGestureEvent? {
            revision &+= 1
            initialContact = nil
            return recognizer.cancelAdmission().flatMap { event in report(event, at: now) }
        }

        mutating func cancel(_ reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> TrackpadGestureEvent? {
            revision &+= 1
            initialContact = nil
            let event =
                switch configuration {
                case let next? where next != recognizer.configuration: recognizer.configure(next)
                default: recognizer.cancel(reason)
                }
            return event.flatMap { event in report(event, at: now) }
        }

        mutating func report(_ event: TouchRecognizer.Event, at now: Duration, using policy: MultitouchPolicy = .default) -> TrackpadGestureEvent? {
            let held = gesture
            let step = held.map { event.phase.isTerminal ? $0.step : policy.pinchStep(of: event) } ?? 0
            let reported = held.map { held in TrackpadGestureEvent(recognized: event, session: held.session, receivedAt: now, pinchSteps: step - held.step) }
            gesture = event.phase.isTerminal ? nil : held.map { ($0.session, step) }
            terminal = event.phase.isTerminal ? reported : terminal
            return reported
        }
    }

    private struct Outcome: Sendable {
        var event: TrackpadGestureEvent?
        var deliver: (@Sendable () -> Void)?
        var terminate: (@Sendable () -> Void)?
        var withdrawn: Task<Void, Never>?
        var initialContact: InitialContact?
        var close: (@Sendable () -> Void)?
        var drain: Drain?
    }

    private struct Stream: Sendable {
        let device: MultitouchDevice
        let capacity: Int
        let observes: Bool
        let broadcast: Broadcast<InputEvent>
        let terminated: @Sendable (TrackpadGestureEvent) -> Void
        var contact: Contact
        var opened: (senderID: UInt64?, close: @Sendable () -> Void)?
        var association: Association?
        var lookup: Task<Void, Never>?
        var pending: Deque<PendingEvent> = []
        var cancellation: WindowController.ContactObservation?
        var loss: Duration?
        var generation: UInt64 = 0
        var acceptingSince = Duration.zero

        var isReady: Bool { opened != nil && (cancellation != nil || loss != nil || !pending.isEmpty) }

        func awaits(_ id: UUID) -> Bool { contact.initialContact?.id == id && loss == nil }

        func contains(_ reading: Reading) -> Bool { contact.registrationID == reading.registrationID && reading.generation == generation }

        mutating func discard(at now: Duration) {
            acceptingSince = max(acceptingSince, now)
            generation &+= 1
            association?.valid.store(false, ordering: .releasing)
            loss = nil
            pending.removeAll(keepingCapacity: true)
        }

        mutating func append(_ pendingEvent: PendingEvent?, at now: Duration) {
            switch pendingEvent {
            case let pendingEvent? where pending.count < capacity: pending.append(pendingEvent)
            case .some, nil:
                discard(at: now)
                loss = now
            }
        }

        mutating func answer(_ confirmed: Bool, for id: UUID, at now: Duration) {
            switch contact.initialContact {
            case let contact? where contact.id == id && contact.isConfirmed == nil && loss == nil: append(.answer(id, confirmed), at: now)
            case .some, nil: return
            }
        }

        mutating func next() -> Work? {
            switch (opened != nil, loss) {
            case (false, _): return nil
            case (true, _) where cancellation != nil: return cancellation.take().map(Work.cancellation)
            case (true, let now?):
                loss = nil
                return .gap(cancel(.gap, at: now))
            case (true, nil):
                switch pending.popFirst() {
                case .sample(let frame, let reading): return .sample(frame, reading, contact)
                case .answer(let id, let confirmed):
                    contact.initialContact?.confirm(confirmed, for: id)
                    return next()
                case nil: return nil
                }
            }
        }

        mutating func withdraw(_ reason: TouchRecognizer.Cancellation, at now: Duration, gesture: TouchRecognizer.Event? = nil, sender: GestureSender? = nil) {
            let held = association.take()
            held?.valid.store(false, ordering: .releasing)
            cancellation =
                observes && opened != nil
                ? WindowController.ContactObservation(
                    device: device, registrationID: contact.registrationID, senderID: held?.sender.id ?? cancellation?.senderID ?? sender?.id, receivedAt: now, pointer: nil,
                    gesture: gesture ?? cancellation?.gesture, update: .cancelled(reason)) : nil
        }

        mutating func outcome(_ event: TrackpadGestureEvent?, replacing previous: UUID?) -> Outcome {
            let replaced = previous != contact.initialContact?.id
            let deliver = event.flatMap { broadcast.enqueue(element: .trackpadGesture($0)) }
            let terminal = event.flatMap { event in event.phase.isTerminal ? event : nil }
            let terminate = terminal.map { event in { @Sendable [terminated] in terminated(event) } }
            return Outcome(
                event: event, deliver: deliver, terminate: terminate, withdrawn: replaced ? lookup.take() : nil,
                initialContact: replaced && contact.initialContact?.isConfirmed == nil ? contact.initialContact : nil)
        }

        mutating func cancel(_ reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> Outcome {
            let previous = contact.initialContact?.id
            let event = contact.cancel(reason, at: now, applying: configuration)
            withdraw(reason, at: now, gesture: contact.recognizer.observedEvent)
            return outcome(event, replacing: previous)
        }

        mutating func project(_ projection: TrackpadGestureEvent.Projection, at now: Duration) -> Outcome? {
            let previous = contact.initialContact?.id
            let cancelled = contact.accepts(projection) ? nil : contact.cancelAdmission(at: now)
            return cancelled != nil || previous != contact.initialContact?.id ? outcome(cancelled, replacing: previous) : nil
        }

        mutating func commit(_ next: Contact, event: TrackpadGestureEvent?, at reading: Reading, projection: TrackpadGestureEvent.Projection) -> Outcome? {
            let previous = contact.initialContact?.id
            switch next.revision {
            case _ where !contains(reading): return nil
            case contact.revision where next.accepts(projection):
                contact = next
                return outcome(event, replacing: previous)
            default:
                contact.recognizer = next.recognizer
                let cancelled = contact.cancelAdmission(at: reading.receivedAt)
                return outcome(cancelled, replacing: previous)
            }
        }

        mutating func observation(for frame: MultitouchDevice.Frame, at reading: Reading, sender: GestureSender?, watch: DeviceWatch?) -> WindowController.ContactObservation? {
            let recognizer = contact.recognizer
            let gesture = recognizer.observedEvent
            switch reading.sender {
            case _ where !contains(reading): return nil
            case _ where recognizer.hasLostSelection:
                withdraw(.selectionChanged, at: reading.receivedAt, gesture: gesture, sender: reading.sender)
                return cancellation.take()
            case _ where association != nil && (reading.sender == nil || reading.sender != sender):
                withdraw(.interrupted, at: reading.receivedAt, gesture: gesture?.phase.isTerminal == true ? gesture : nil)
                return cancellation.take()
            default:
                let proven = reading.sender == sender ? sender : nil
                association = proven.map { association ?? Association($0, watch: watch) }
                let selected = MultitouchDevice.Frame(deviceID: frame.deviceID, contacts: recognizer.contacts, timestamp: frame.timestamp, number: frame.number)
                return WindowController.ContactObservation(
                    device: device, registrationID: reading.registrationID, senderID: proven?.id, receivedAt: reading.receivedAt, pointer: reading.pointer, gesture: gesture,
                    update: .frame(selected, isResting: recognizer.isResting), association: association)
            }
        }
    }

    private struct Registry: Sendable {
        var policy: MultitouchPolicy
        var projection: TrackpadGestureEvent.Projection
        var streams: [UInt64: Stream] = [:]
        var draining: [UInt64: Drain] = [:]
        var senders: [UInt64: (device: UInt64, identity: GestureSender)] = [:]
        var publications = SerialQueue<[UInt64: GestureSender]>()
        var senderGeneration: UInt64 = 0
        var inputRevision: UInt64 = 0
        var availability = Availability.gestures
        var availableSince = Duration.zero
        var isStopped = false

        mutating func reserve(_ id: UInt64) -> Drain? {
            let drain = draining[id] == nil && streams[id]?.isReady == true ? Drain(id: id) : nil
            draining[id] = draining[id] ?? drain
            return drain
        }

        mutating func next(_ id: UInt64) -> Work? {
            let work = (draining[id]?.retiring.take()).map(Work.cancellation) ?? streams[id]?.next()
            draining[id] = work == nil ? nil : draining[id]
            return work
        }

        mutating func cancel(_ id: UInt64, because reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> Outcome? {
            streams[id]?.discard(at: now)
            var outcome = streams[id]?.cancel(reason, at: now, applying: configuration)
            outcome?.drain = reserve(id)
            return outcome
        }

        mutating func retire(_ id: UInt64, because reason: TouchRecognizer.Cancellation, at now: Duration) -> Outcome? {
            var outcome = cancel(id, because: reason, at: now)
            let stream = streams.removeValue(forKey: id)
            let terminal = draining[id]?.retiring ?? stream?.cancellation
            draining[id]?.retiring = terminal
            outcome?.close = stream?.opened?.close
            return outcome
        }

        func sender(for id: UInt64) -> GestureSender? {
            let stream = availability == .gestures && !isStopped ? streams[id] : nil
            let sender = stream?.opened?.senderID.flatMap { sender in senders[sender]?.identity }
            return sender?.registrationID == stream?.contact.registrationID ? sender : nil
        }
    }

    private final class Delivery: Sendable {
        let registry: Mutex<Registry>
        let frames: Broadcast<MultitouchDevice.Frame>?
        let observe: (@Sendable (WindowController.ContactObservation) -> Void)?

        init(policy: MultitouchPolicy, projection: TrackpadGestureEvent.Projection, frames: Broadcast<MultitouchDevice.Frame>?, observe: (@Sendable (WindowController.ContactObservation) -> Void)?) {
            (self.frames, self.observe) = (frames, observe)
            registry = Mutex(Registry(policy: policy, projection: projection))
        }
    }

    private struct Drain: Sendable {
        let id: UInt64
        var retiring: WindowController.ContactObservation?

        let finished = Deferred<Void, Never>()

        func schedule(on owner: MultitouchRecognizer) {
            owner.client.schedule { [delivery = owner.delivery, weak owner, id, finished] in
                defer { finished.resolve() }
                sequence(state: id) { id in delivery.registry.withLock { $0.next(id) } }.forEach { work in
                    switch work {
                    case .cancellation(let notice):
                        delivery.frames?.yield(.init(deviceID: notice.device.id, contacts: [], timestamp: notice.receivedAt, number: 0))
                        notice.send(to: delivery.observe)
                    case .gap(let outcome): owner?.settle(outcome)
                    case .sample(let frame, let reading, let contact):
                        delivery.frames?.yield(.init(deviceID: frame.deviceID, contacts: frame.contacts, timestamp: reading.receivedAt, number: frame.number))
                        owner?.receive(frame, reading: reading, contact: contact)
                    }
                }
            }
        }
    }

    private let client: MultitouchClient
    private let watch: DeviceWatch?
    private let broadcast: Broadcast<InputEvent>
    private let delivery: Delivery
    private let capacity: Int
    private let sendersChanged: @Sendable ([UInt64: GestureSender]) -> Void
    private let terminated: @Sendable (TrackpadGestureEvent) -> Void

    init(
        client: MultitouchClient, watch: DeviceWatch? = nil, policy: MultitouchPolicy = .default, broadcast: Broadcast<InputEvent> = Broadcast(), projection: TrackpadGestureEvent.Projection = .init(),
        frames: Broadcast<MultitouchDevice.Frame>? = nil, observeContacts: (@Sendable (WindowController.ContactObservation) -> Void)? = nil, capacity: Int = WindowSettings.Input().eventBufferCapacity,
        sendersChanged: @escaping @Sendable ([UInt64: GestureSender]) -> Void = { _ in }, terminated: @escaping @Sendable (TrackpadGestureEvent) -> Void = { _ in }
    ) {
        var policy = policy
        policy.clamp()
        (self.client, self.watch, self.broadcast, self.sendersChanged, self.terminated) = (client, watch, broadcast, sendersChanged, terminated)
        self.capacity = max(1, capacity)
        delivery = Delivery(policy: policy, projection: projection, frames: frames, observe: observeContacts)
    }

    deinit { stop() }

    var activeDeviceCount: Int { delivery.registry.withLock { registry in registry.streams.values.count { stream in stream.opened != nil } } }

    // --- [DEVICES]

    func start() throws(WindowControlError) { try refresh(nil) }

    func configure(_ policy: MultitouchPolicy) throws(WindowControlError) {
        var policy = policy
        policy.clamp()
        try refresh(policy)
    }

    func stop() {
        let now = client.uptime()
        let retired = delivery.registry.withLock { registry in
            registry.isStopped = true
            return registry.streams.keys.sorted().compactMap { registry.retire($0, because: .interrupted, at: now) }
        }
        retired.forEach(settle)
        publish([])
    }

    func finish() async {
        stop()
        let pending = delivery.registry.withLock { registry in registry.draining.values.map(\.finished) }
        await pending.async.forEach { drain in _ = await drain.wait() }
    }

    func devicesChanged(_ change: HIDDiscovery.Change) {
        let listing: Result<[MultitouchDevice], TrackpadError>? =
            switch change {
            case .matched: nil
            case .removed: Result { () throws(TrackpadError) in try client.attachedDevices() }
            }
        let attached = listing?.success
        retire { device in listing != nil && (device.registryID == nil || attached?.contains { item in (item.id, item.registryID) == (device.id, device.registryID) } == false) }
        publish([])
    }

    private func refresh(_ requested: MultitouchPolicy?) throws(WindowControlError) {
        let unobserved: @Sendable () -> Bool = { true }
        let isCurrent = watch?.evidence() ?? unobserved
        let now = client.uptime()
        let (policy, cancelled) = delivery.registry.withLock { registry -> (MultitouchPolicy, [Outcome]) in
            switch requested {
            case let policy? where policy != registry.policy:
                registry.policy = policy
                return (policy, registry.streams.keys.sorted().compactMap { registry.cancel($0, because: .policyChanged, at: now, applying: policy.recognition) })
            default: return (registry.policy, [])
            }
        }
        cancelled.forEach(settle)
        let listing = Result { () throws(TrackpadError) in try client.attachedDevices() }
        let listed = isCurrent() ? listing.success : nil
        let all = delivery.frames != nil
        let eligible: [MultitouchDevice.ID: MultitouchDevice] = (listed ?? []).lazy.filter { device in all || policy.devices.contains(device) }.keyed(by: \.id) { _, first, next in
            switch (first.registryID, next.registryID) {
            case (nil, .some): next
            case (let current?, let candidate?) where candidate < current: next
            case (.some, _), (nil, nil): first
            }
        }
        retire { device in !all && !policy.devices.contains(device) || listed != nil && eligible[device.id] != device }
        let unopened: [MultitouchDevice] = delivery.registry.withLock { registry in eligible.values.filter { device in registry.streams[device.id] == nil } }
        let missing = unopened.sorted { first, next in first.id < next.id }
        let failures = missing.map { device -> WindowControlError? in
            reserve(device, for: policy, whileCurrent: isCurrent).flatMap { registration in
                WindowControlError.failure { () throws(WindowControlError) in try open(device, registration, for: policy, whileCurrent: isCurrent) }
            }
        }
        publish(isCurrent() ? listed ?? [] : [])
        try WindowControlError(isCurrent() ? [listing.failure.map(WindowControlError.trackpad)] + failures : [])?.raise()
    }

    private func reserve(_ device: MultitouchDevice, for policy: MultitouchPolicy, whileCurrent isCurrent: () -> Bool) -> UUID? {
        delivery.registry.withLock { registry in
            switch registry.streams[device.id] {
            case nil where !registry.isStopped && registry.policy == policy && isCurrent():
                let contact = Contact(recognizer: TouchRecognizer(deviceID: device.id, configuration: policy.recognition))
                registry.streams[device.id] = Stream(
                    device: device, capacity: capacity, observes: delivery.observe != nil || delivery.frames != nil, broadcast: broadcast, terminated: terminated, contact: contact)
                return contact.registrationID
            case .some, nil: return nil
            }
        }
    }

    private func open(_ device: MultitouchDevice, _ registration: UUID, for policy: MultitouchPolicy, whileCurrent isCurrent: () -> Bool) throws(WindowControlError) {
        let id = device.id
        let opening = Result { () throws(WindowControlError) in try client.startDevice(device) { [weak self] time in self?.receiver(for: device, registration: registration, at: time) ?? { _ in } } }
        let outcome = delivery.registry.withLock { registry -> Outcome in
            switch registry.streams[id]?.contact.registrationID {
            case registration? where opening.success != nil && !registry.isStopped && registry.policy == policy && isCurrent():
                registry.streams[id]?.opened = opening.success
                return Outcome(drain: registry.reserve(id))
            case registration?:
                registry.streams[id] = nil
                return Outcome(close: opening.success?.close)
            case .some, nil: return Outcome(close: opening.success?.close)
            }
        }
        settle(outcome)
        try opening.failure?.raise()
    }

    private func retire(_ isStale: (MultitouchDevice) -> Bool) {
        let now = client.uptime()
        delivery.registry.withLock { registry in
            let ids = registry.streams.compactMap { id, stream in isStale(stream.device) ? id : nil }
            return ids.sorted().compactMap { registry.retire($0, because: .deviceRemoved, at: now) }
        }.forEach(settle)
    }

    // --- [SENDERS]

    func claim(of sender: GestureSender) -> GestureClaim? {
        delivery.registry.withLockIfAvailable { registry -> GestureClaim? in
            let stream = registry.senders[sender.id].flatMap { id, identity in identity == sender && registry.sender(for: id) == identity ? registry.streams[id] : nil }
            return stream.flatMap { stream in stream.loss == nil && watch?.isCurrent != false ? GestureClaim(tracking: stream.contact.gesture?.session.id, terminal: stream.contact.terminal) : nil }
        } ?? nil
    }

    private func publish(_ listed: [MultitouchDevice]) {
        let (devices, senders) = (listed.grouped(by: \.id), listed.grouped(by: \.senderID))
        let now = client.uptime()
        let withdrawals = delivery.registry.withLock { registry -> [Drain] in
            let opened = registry.streams.values.filter { registry.policy.devices.contains($0.device) }.grouped { $0.opened?.senderID }
            let owners = senders.compactMap { sender, matches -> (UInt64, MultitouchDevice.ID, UUID)? in
                switch (sender, matches.first, opened[sender]?.first) {
                case (let id?, let device?, let stream?) where id != 0 && matches.count == 1 && opened[id]?.count == 1 && devices[device.id]?.count == 1 && stream.device == device:
                    (id, device.id, stream.contact.registrationID)
                default: nil
                }
            }
            switch owners.count {
            case registry.senders.count where owners.allSatisfy({ id, _, registration in registry.senders[id]?.identity.registrationID == registration }): return []
            default:
                registry.senderGeneration &+= 1
                let senderGeneration = registry.senderGeneration
                let previous = registry.senders
                registry.senders = Dictionary(
                    uniqueKeysWithValues: owners.map { id, device, registration in (id, (device, GestureSender(id: id, registrationID: registration, generation: senderGeneration))) })
                registry.publications.append(registry.senders.mapValues(\.identity))
                return previous.values.compactMap { id, sender in
                    switch registry.streams[id]?.association {
                    case let held? where held.sender == sender:
                        registry.streams[id]?.withdraw(.interrupted, at: now)
                        return registry.reserve(id)
                    default: return nil
                    }
                }
            }
        }
        sequence(state: false) { [delivery] owns in delivery.registry.withLock { $0.publications.next(&owns) } }.forEach(sendersChanged)
        withdrawals.forEach { $0.schedule(on: self) }
    }

    // --- [INPUT]

    func update(_ projection: TrackpadGestureEvent.Projection, availability: Availability, at now: Duration) {
        delivery.registry.withLock { registry -> [Outcome] in
            let previous = exchange(&registry.projection, with: projection)
            let prior = exchange(&registry.availability, with: availability)
            registry.inputRevision &+= prior == availability ? 0 : 1
            registry.availableSince = prior == availability ? registry.availableSince : now
            switch availability {
            case .offline where prior != .offline, .contacts where prior == .gestures: return registry.streams.keys.sorted().compactMap { registry.cancel($0, because: .interrupted, at: now) }
            case .gestures where previous != projection: return registry.streams.keys.sorted().compactMap { registry.streams[$0]?.project(projection, at: now) }
            case .gestures, .contacts, .offline: return []
            }
        }.forEach(settle)
    }

    func interrupt() {
        let now = client.uptime()
        delivery.registry.withLock { registry -> [Outcome] in
            registry.inputRevision &+= 1
            return registry.availability != .gestures ? [] : registry.streams.keys.sorted().compactMap { registry.cancel($0, because: .interrupted, at: now) }
        }.forEach(settle)
    }

    func admits(_ gesture: TrackpadGestureEvent) async -> Bool {
        await watch?.caughtUp()
        return isCurrent(gesture)
    }

    func isCurrent(_ gesture: TrackpadGestureEvent) -> Bool {
        delivery.registry.withLock { registry in
            let stream = registry.streams[gesture.deviceID]
            return registry.availability == .gestures && !registry.isStopped && registry.inputRevision == gesture.session.inputRevision && stream?.opened != nil && stream?.loss == nil
                && stream?.contact.registrationID == gesture.session.registrationID && stream?.contact.revision == gesture.session.recognitionRevision
        }
    }

    private func receiver(for device: MultitouchDevice, registration: UUID, at now: Duration) -> @Sendable (MultitouchDevice.Frame?) -> Void {
        let id = device.id
        let sample = delivery.registry.withLock { registry -> Reading? in
            switch registry.streams[id] {
            case let stream?
            where stream.contact.registrationID == registration && now >= max(stream.acceptingSince, registry.availableSince) && !registry.isStopped && registry.availability != .offline
                && (registry.availability == .gestures || delivery.frames != nil):
                let recognizes = registry.availability == .gestures && registry.policy.devices.contains(device)
                let sender = recognizes && watch?.isCurrent != false ? registry.sender(for: id) : nil
                return Reading(
                    device: device, registrationID: registration, generation: stream.generation, receivedAt: now, policy: registry.policy, projection: registry.projection, sender: sender,
                    inputRevision: registry.inputRevision, recognizes: recognizes)
            default: return nil
            }
        }
        switch sample {
        case nil: return { _ in }
        case var reading?:
            let pointer = reading.recognizes && (delivery.observe != nil || reading.projection.admits) ? client.pointer() : nil
            reading.pointer = pointer.flatMap { $0.location.isFinite ? $0 : nil }
            return { [weak self, reading] frame in self?.enqueue(frame, at: reading) }
        }
    }

    private func enqueue(_ frame: MultitouchDevice.Frame?, at reading: Reading) {
        let id = reading.device.id
        delivery.registry.withLock { registry -> Drain? in
            switch registry.streams[id] {
            case let stream? where stream.contains(reading):
                registry.streams[id]?.append(frame.map { .sample($0, reading) }, at: reading.receivedAt)
                return registry.reserve(id)
            default: return nil
            }
        }?.schedule(on: self)
    }

    private func answer(_ confirmation: Bool, for initialContact: UUID, on id: UInt64) {
        let now = client.uptime()
        delivery.registry.withLock { registry in
            registry.streams[id]?.answer(confirmation, for: initialContact, at: now)
            return registry.reserve(id)
        }?.schedule(on: self)
    }

    private func receive(_ frame: MultitouchDevice.Frame, reading: Reading, contact: consuming Contact) {
        let previous = contact.recognizer.lastFrame
        let event = reading.recognizes ? contact.receive(frame, reading: reading) : nil
        let (current, id) = (contact.recognizer.lastFrame, frame.deviceID)
        let isNew = reading.recognizes && current.map { current in current.timestamp != previous?.timestamp || current.number != previous?.number } == true
        let outcome = isNew ? delivery.registry.withLock { registry in registry.streams[id]?.commit(contact, event: event, at: reading, projection: registry.projection) } : nil
        settle(outcome)
        outcome?.initialContact?.lookUp(for: id, on: self)
        let actuate = haptic(for: outcome?.event, at: reading, on: id)
        actuate?()
        let observation =
            outcome == nil || delivery.observe == nil
            ? nil
            : delivery.registry.withLock { registry in
                let sender = watch?.isCurrent == false ? nil : registry.sender(for: id)
                return registry.streams[id]?.observation(for: frame, at: reading, sender: sender, watch: watch)
            }
        observation?.send(to: delivery.observe)
    }

    private func haptic(for event: TrackpadGestureEvent?, at reading: Reading, on id: UInt64) -> (() -> Void)? {
        let session = event?.phase == .began ? event?.session.id : nil
        let isTracking: @Sendable () -> Bool = { [weak self] in
            session.flatMap { session in self?.delivery.registry.withLock { registry in registry.streams[id]?.loss == nil && registry.streams[id]?.contact.gesture?.session.id == session } } == true
        }
        return reading.policy.haptic.flatMap { haptic in isTracking() ? { [client] in client.actuateHaptic(haptic, reading.device, isTracking) } : nil }
    }

    private func settle(_ outcome: Outcome?) {
        outcome?.withdrawn?.cancel()
        outcome?.terminate?()
        outcome?.deliver?()
        outcome?.close?()
        outcome?.drain?.schedule(on: self)
    }
}
