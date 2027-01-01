internal import Algorithms
internal import Concurrency
public import CoreGraphics
internal import DequeModule
internal import Desktop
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
            case frame(MultitouchDevice.Frame, maximumDrift: Double?)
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
    }
}

public enum GestureActivationRegion: Codable, Hashable, Sendable {
    case anywhere
    case titlebar(height: Double = 50)
    case titleElement(height: Double = 50)

    var height: Double? {
        switch self {
        case .anywhere: nil
        case .titlebar(let height), .titleElement(let height): max(0, height)
        }
    }
}

@MemberwiseInit(.public) public struct MultitouchPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var recognition: TouchRecognizer.Configuration = .init()
    public var maximumPinchRing = 32
    public var haptic: MultitouchDevice.Haptic? = .alignment
    public var builtInTrackpadOnly = false
    public var activationRegion: GestureActivationRegion = .anywhere
    public var activationFingerCounts: Set<Int>? = nil

    mutating func clamp() {
        maximumPinchRing = min(max(1, maximumPinchRing), Int.max / 4)
        let defaults = Self.default.recognition
        recognition.swipeThreshold = recognition.swipeThreshold.clamped(to: 0.005 ... .greatestFiniteMagnitude, fallback: defaults.swipeThreshold)
        recognition.pinchThreshold = recognition.pinchThreshold.clamped(to: 0.01 ... .greatestFiniteMagnitude, fallback: defaults.pinchThreshold)
        recognition.rotationThresholdRadians = recognition.rotationThresholdRadians.clamped(to: 0.02 ... .greatestFiniteMagnitude, fallback: defaults.rotationThresholdRadians)
        recognition.axisLockThreshold = recognition.axisLockThreshold.clamped(to: 0.005 ... .greatestFiniteMagnitude, fallback: defaults.axisLockThreshold)
        recognition.maxContactMajorAxis = recognition.maxContactMajorAxis.clamped(to: 1 ... .greatestFiniteMagnitude, fallback: defaults.maxContactMajorAxis)
        recognition.edgeExclusionMargin = recognition.edgeExclusionMargin.clamped(to: 0...0.25, fallback: defaults.edgeExclusionMargin)
        recognition = recognition.normalized
    }
}

struct MultitouchClient: Sendable {
    var attachedDevices: @Sendable () throws(TrackpadError) -> [MultitouchDevice] = { () throws(TrackpadError) in throw .unavailable }

    var startDevice:
        @Sendable (MultitouchDevice, @escaping @Sendable () -> @Sendable (MultitouchDevice.Frame?) -> Void) throws(WindowControlError) -> (senderID: UInt64?, close: @Sendable () -> Void) = {
            _, _ throws(WindowControlError) in throw .trackpad(.unavailable)
        }

    var schedule: @Sendable (@escaping @Sendable () -> Void) -> Void = { work in work() }
    var actuateHaptic: @Sendable (MultitouchDevice.Haptic, MultitouchDevice, @escaping @Sendable () -> Bool) -> Void = { _, _, _ in }
    var lookup: @Sendable (TrackpadGestureEvent.Origin, @escaping @Sendable (Bool) -> Void) -> Task<Void, Never> = { _, answer in Task { answer(false) } }
    var uptime: @Sendable () -> Duration = EventTapClient.live.uptime
    var pointer: @Sendable () -> (location: CGPoint, modifiers: Set<Modifier>)? = { nil }

    static func live(confirming confirms: @escaping @Sendable (TrackpadGestureEvent.Origin) async -> Bool) -> Self {
        Self(
            attachedDevices: MultitouchDevice.attached,
            startDevice: { device, makeReceiver throws(WindowControlError) in
                let subscription = try WindowControlError.catching { try device.subscribe(makeReceiver: makeReceiver) }
                return (subscription.senderID, subscription.cancel)
            }, schedule: { work in DispatchQueue.global().async(execute: work) },
            actuateHaptic: { haptic, device, isCurrent in
                do throws(TrackpadError) {
                    let outcome = try device.actuate(haptic, allowingFallback: isCurrent)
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
        var pointer: (location: CGPoint, modifiers: Set<Modifier>)?
    }

    private enum Receipt: Sendable {
        case sample(MultitouchDevice.Frame, Reading)
        case answer(UUID, Bool)
    }

    private enum Work: Sendable {
        case sample(MultitouchDevice.Frame, Reading, Contact)
        case gap(Outcome)
        case cancellation(WindowController.ContactObservation)
    }

    private struct Landing: Sendable {
        let id = UUID()
        let origin: TrackpadGestureEvent.Origin
        let reading: Reading
        var isConfirmed: Bool?

        init?(_ contacts: [MultitouchContact], at reading: Reading) {
            let restricted = reading.policy.activationFingerCounts?.contains(contacts.count) ?? (contacts.count == 2)
            let region = restricted ? reading.policy.activationRegion : .anywhere
            switch reading.pointer.flatMap({ pointer in reading.projection.origin(at: pointer.location, modifiers: pointer.modifiers, region: region) }) {
            case let origin?: (self.origin, self.reading, isConfirmed) = (origin, reading, region == .anywhere ? true : nil)
            case nil: return nil
            }
        }

        func remainsEligible(in projection: TrackpadGestureEvent.Projection) -> Bool {
            projection.admits && projection.radialInvocation == reading.projection.radialInvocation && (origin.region == .anywhere || projection.accepts(origin))
        }

        func session(for event: TouchRecognizer.Event, at current: Reading, revision: UInt64) -> TrackpadGestureEvent.Session? {
            let admits = isConfirmed == true && current.projection.admits && reading.inputRevision == current.inputRevision
            let decision = admits ? TrackpadGestureEvent.Kind(event).flatMap { reading.projection.claims($0, at: origin) } : nil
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
        var landing: Landing?
        var gesture: (session: TrackpadGestureEvent.Session, ring: Int)?
        var terminal: TrackpadGestureEvent?

        mutating func receive(_ frame: MultitouchDevice.Frame, reading: Reading) -> TrackpadGestureEvent? {
            var landing = landing
            var opened: TrackpadGestureEvent.Session?
            let event = recognizer.process(
                frame,
                allowsStart: { contacts in
                    landing = Landing(contacts, at: reading)
                    return landing != nil
                },
                admitting: { [revision] event in
                    opened = landing?.session(for: event, at: reading, revision: revision)
                    return opened != nil
                })
            self.landing = opened == nil && recognizer.isTracking ? landing : nil
            gesture = opened.map { session in (session, 0) } ?? gesture
            return event.flatMap { event in report(event, at: reading.receivedAt, using: reading.policy) }
        }

        func accepts(_ projection: TrackpadGestureEvent.Projection) -> Bool { gesture.map { projection.accepts($0.session.decision) } ?? landing?.remainsEligible(in: projection) ?? true }

        mutating func cancelAdmission(at now: Duration) -> TrackpadGestureEvent? {
            revision &+= 1
            landing = nil
            return recognizer.cancelAdmission().flatMap { event in report(event, at: now) }
        }

        mutating func cancel(_ reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> TrackpadGestureEvent? {
            revision &+= 1
            landing = nil
            let event =
                switch configuration {
                case let next? where next != recognizer.configuration: recognizer.configure(next)
                default: recognizer.cancel(reason)
                }
            return event.flatMap { event in report(event, at: now) }
        }

        mutating func report(_ event: TouchRecognizer.Event, at now: Duration, using policy: MultitouchPolicy = .default) -> TrackpadGestureEvent? {
            let reported = TrackpadGestureEvent.Kind(event).flatMap { kind in gesture.map { held in (kind, held, event.phase.isTerminal ? held.ring : kind.pinchRing(using: policy)) } }
            gesture = event.phase.isTerminal ? nil : reported.map { _, held, ring in (held.session, ring) } ?? gesture
            let projected = reported.map { kind, held, ring in
                TrackpadGestureEvent(
                    deviceID: event.deviceID, kind: kind, transition: event.transition, session: held.session, translation: event.translation, centroid: event.centroid, timestamp: event.timestamp,
                    receivedAt: now, velocity: event.velocity, pinchSteps: ring - held.ring)
            }
            terminal = event.phase.isTerminal ? projected : terminal
            return projected
        }
    }

    private struct Outcome: Sendable {
        var event: TrackpadGestureEvent?
        var deliver: (@Sendable () -> Void)?
        var withdrawn: Task<Void, Never>?
        var landing: Landing?
        var close: (@Sendable () -> Void)?
        var drain: Drain?
    }

    private struct Stream: Sendable {
        let device: MultitouchDevice
        let capacity: Int
        let observes: Bool
        let broadcast: Broadcast<InputEvent>
        var contact: Contact
        var opened: (senderID: UInt64?, close: @Sendable () -> Void)?
        var association: Association?
        var lookup: Task<Void, Never>?
        var pending: Deque<Receipt> = []
        var cancellation: WindowController.ContactObservation?
        var loss: Duration?
        var generation: UInt64 = 0

        var isReady: Bool { opened != nil && (cancellation != nil || loss != nil || !pending.isEmpty) }

        func contains(_ reading: Reading) -> Bool { contact.registrationID == reading.registrationID && reading.generation == generation }

        mutating func discard() {
            generation &+= 1
            association?.valid.store(false, ordering: .releasing)
            loss = nil
            pending.removeAll(keepingCapacity: true)
        }

        mutating func append(_ receipt: Receipt?, at now: Duration) {
            switch receipt {
            case let receipt? where pending.count < capacity: pending.append(receipt)
            default:
                discard()
                loss = now
            }
        }

        mutating func answer(_ confirmed: Bool, for id: UUID, at now: Duration) {
            switch contact.landing {
            case let landing? where landing.id == id && landing.isConfirmed == nil && loss == nil: append(.answer(id, confirmed), at: now)
            default: break
            }
        }

        mutating func next() -> Work? {
            switch opened {
            case nil: return nil
            case .some:
                switch (cancellation.take(), loss) {
                case (let notice?, _): return .cancellation(notice)
                case (nil, let now?):
                    loss = nil
                    return .gap(cancel(.gap, at: now))
                case (nil, nil): break
                }
                while let receipt = pending.popFirst() {
                    switch receipt {
                    case .sample(let frame, let reading): return .sample(frame, reading, contact)
                    case .answer(let id, let confirmed) where contact.landing?.id == id && contact.landing?.isConfirmed == nil: contact.landing?.isConfirmed = confirmed
                    case .answer: continue
                    }
                }
                return nil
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
            let replaced = previous != contact.landing?.id
            let deliver = event.flatMap { broadcast.enqueue([.trackpadGesture($0)]) }
            return Outcome(event: event, deliver: deliver, withdrawn: replaced ? lookup.take() : nil, landing: replaced && contact.landing?.isConfirmed == nil ? contact.landing : nil)
        }

        mutating func cancel(_ reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> Outcome {
            let previous = contact.landing?.id
            let event = contact.cancel(reason, at: now, applying: configuration)
            withdraw(reason, at: now, gesture: contact.recognizer.observedEvent)
            return outcome(event, replacing: previous)
        }

        mutating func project(_ projection: TrackpadGestureEvent.Projection, at now: Duration) -> Outcome? {
            let previous = contact.landing?.id
            let cancelled = contact.accepts(projection) ? nil : contact.cancelAdmission(at: now)
            return cancelled != nil || previous != contact.landing?.id ? outcome(cancelled, replacing: previous) : nil
        }

        mutating func commit(_ next: Contact, event: TrackpadGestureEvent?, at reading: Reading, projection: TrackpadGestureEvent.Projection) -> Outcome? {
            let previous = contact.landing?.id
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
            case _ where recognizer.selectionLost:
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
                    update: .frame(selected, maximumDrift: recognizer.maximumDrift), association: association)
            }
        }
    }

    private struct Registry: Sendable {
        var policy: MultitouchPolicy
        var projection: TrackpadGestureEvent.Projection
        let drains: DispatchGroup
        var streams: [UInt64: Stream] = [:]
        var draining: [UInt64: Drain] = [:]
        var senders: [UInt64: (device: UInt64, identity: GestureSender)] = [:]
        var publications = SerialQueue<[UInt64: GestureSender]>()
        var inventory: UInt64 = 0
        var inputRevision: UInt64 = 0
        var isBlocked = false
        var isStopped = false

        mutating func reserve(_ id: UInt64) -> Drain? {
            switch draining[id] {
            case nil where streams[id]?.isReady == true:
                drains.enter()
                let drain = Drain(id: id)
                draining[id] = drain
                return drain
            default: return nil
            }
        }

        mutating func next(_ id: UInt64) -> Work? {
            switch (draining[id]?.retiring.take()).map(Work.cancellation) ?? streams[id]?.next() {
            case let work?: return work
            case nil:
                draining[id] = nil
                return nil
            }
        }

        mutating func cancel(_ id: UInt64, because reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> Outcome? {
            streams[id]?.discard()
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
            switch streams[id] {
            case let stream? where !isBlocked && !isStopped:
                let sender = stream.opened?.senderID.flatMap { senders[$0]?.identity }
                return sender?.registrationID == stream.contact.registrationID ? sender : nil
            default: return nil
            }
        }
    }

    private final class Delivery: Sendable {
        let registry: Mutex<Registry>
        let drains = DispatchGroup()
        let observe: (@Sendable (WindowController.ContactObservation) -> Void)?

        init(policy: MultitouchPolicy, projection: TrackpadGestureEvent.Projection, observe: (@Sendable (WindowController.ContactObservation) -> Void)?) {
            self.observe = observe
            registry = Mutex(Registry(policy: policy, projection: projection, drains: drains))
        }
    }

    private struct Drain: Sendable {
        let id: UInt64
        var retiring: WindowController.ContactObservation?

        func schedule(on owner: MultitouchRecognizer) {
            owner.client.schedule { [delivery = owner.delivery, weak owner, id] in
                defer { delivery.drains.leave() }
                while let work = delivery.registry.withLock({ $0.next(id) }) {
                    switch work {
                    case .cancellation(let notice): delivery.observe?(notice)
                    case .gap(let outcome): owner?.settle(outcome)
                    case .sample(let frame, let reading, let contact): owner?.receive(frame, reading: reading, contact: contact)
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
        observeContacts: (@Sendable (WindowController.ContactObservation) -> Void)? = nil, capacity: Int = WindowSettings.Input().eventBufferCapacity,
        sendersChanged: @escaping @Sendable ([UInt64: GestureSender]) -> Void = { _ in }, terminated: @escaping @Sendable (TrackpadGestureEvent) -> Void = { _ in }
    ) {
        var policy = policy
        policy.clamp()
        (self.client, self.watch, self.broadcast, self.sendersChanged, self.terminated) = (client, watch, broadcast, sendersChanged, terminated)
        self.capacity = max(1, capacity)
        delivery = Delivery(policy: policy, projection: projection, observe: observeContacts)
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
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in delivery.drains.notify(queue: .global()) { finished.resume() } }
    }

    func devicesChanged(_ change: HIDDiscovery.Change) {
        switch change {
        case .matched: ()
        case .removed:
            let attached = try? client.attachedDevices()
            retire { device in device.registryID == nil || attached?.contains { item in (item.id, item.registryID) == (device.id, device.registryID) } == false }
        }
        publish([])
    }

    private func refresh(_ requested: MultitouchPolicy?) throws(WindowControlError) {
        let isCurrent = watch?.evidence() ?? { true }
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
        let eligible: [MultitouchDevice.ID: MultitouchDevice] = (listed ?? []).lazy.filter { device in !policy.builtInTrackpadOnly || device.isBuiltIn }.keyed(by: \.id) { _, first, next in
            switch (first.registryID, next.registryID) {
            case (nil, .some): next
            case (let current?, let candidate?) where candidate < current: next
            default: first
            }
        }
        retire { device in policy.builtInTrackpadOnly && !device.isBuiltIn || listed != nil && eligible[device.id] != device }
        let unopened: [MultitouchDevice] = delivery.registry.withLock { registry in eligible.values.filter { device in registry.streams[device.id] == nil } }
        let missing = unopened.sorted { first, next in first.id < next.id }
        let failures = missing.map { device in WindowControlError.failure { () throws(WindowControlError) in try open(device, policy: policy, whileCurrent: isCurrent) } }
        publish(isCurrent() ? listed ?? [] : [])
        try WindowControlError(isCurrent() ? [listing.failure.map(WindowControlError.trackpad)] + failures : [])?.raise()
    }

    private func open(_ device: MultitouchDevice, policy: MultitouchPolicy, whileCurrent isCurrent: () -> Bool) throws(WindowControlError) {
        let id = device.id
        let reservation = delivery.registry.withLock { registry -> UUID? in
            switch registry.streams[id] {
            case nil where !registry.isStopped && registry.policy == policy && isCurrent():
                let contact = Contact(recognizer: TouchRecognizer(deviceID: id, configuration: policy.recognition))
                registry.streams[id] = Stream(device: device, capacity: capacity, observes: delivery.observe != nil, broadcast: broadcast, contact: contact)
                return contact.registrationID
            default: return nil
            }
        }
        switch reservation {
        case nil: return
        case let registration?:
            let opening = Result { () throws(WindowControlError) in try client.startDevice(device) { [weak self] in self?.receiver(for: device, registration: registration) ?? { _ in } } }
            let outcome = delivery.registry.withLock { registry -> Outcome in
                switch registry.streams[id]?.contact.registrationID {
                case registration? where opening.success != nil && !registry.isStopped && registry.policy == policy && isCurrent():
                    registry.streams[id]?.opened = opening.success
                    return Outcome(drain: registry.reserve(id))
                case registration?: registry.streams[id] = nil
                default: break
                }
                return Outcome(close: opening.success?.close)
            }
            settle(outcome)
            try opening.failure?.raise()
        }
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
            switch registry.senders[sender.id] {
            case (let id, let identity)? where identity == sender && registry.sender(for: id) == identity && watch?.isCurrent != false:
                return registry.streams[id].flatMap { stream in stream.loss == nil ? GestureClaim(tracking: stream.contact.gesture?.session.id, terminal: stream.contact.terminal) : nil }
            default: return nil
            }
        } ?? nil
    }

    private func publish(_ listed: [MultitouchDevice]) {
        let (devices, senders) = (listed.grouped(by: \.id), listed.grouped(by: \.senderID))
        let now = client.uptime()
        let withdrawals = delivery.registry.withLock { registry -> [Drain] in
            let opened = registry.streams.values.grouped { $0.opened?.senderID }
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
                registry.inventory &+= 1
                let inventory = registry.inventory
                let previous = registry.senders
                registry.senders = Dictionary(
                    uniqueKeysWithValues: owners.map { id, device, registration in (id, (device, GestureSender(id: id, registrationID: registration, inventory: inventory))) })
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
        var owns = false
        while let next = delivery.registry.withLock({ $0.publications.next(&owns) }) { sendersChanged(next) }
        withdrawals.forEach { $0.schedule(on: self) }
    }

    // --- [INPUT]

    func update(_ projection: TrackpadGestureEvent.Projection, isBlocked: Bool, at now: Duration) -> (@Sendable () -> Void)? {
        let outcomes = delivery.registry.withLock { registry -> [Outcome] in
            let previous = exchange(&registry.projection, with: projection)
            let blocked = exchange(&registry.isBlocked, with: isBlocked)
            registry.inputRevision &+= blocked == isBlocked ? 0 : 1
            let changed = isBlocked ? !blocked : previous != projection
            return changed
                ? registry.streams.keys.sorted().compactMap { id in isBlocked ? registry.cancel(id, because: .interrupted, at: now) : registry.streams[id]?.project(projection, at: now) } : []
        }
        return outcomes.isEmpty ? nil : { @Sendable [self] in outcomes.forEach(settle) }
    }

    func interrupt() {
        let now = client.uptime()
        delivery.registry.withLock { registry -> [Outcome] in
            registry.inputRevision &+= 1
            return registry.isBlocked ? [] : registry.streams.keys.sorted().compactMap { registry.cancel($0, because: .interrupted, at: now) }
        }.forEach(settle)
    }

    func admits(_ gesture: TrackpadGestureEvent) async -> Bool {
        await watch?.caughtUp()
        return isCurrent(gesture)
    }

    func isCurrent(_ gesture: TrackpadGestureEvent) -> Bool {
        delivery.registry.withLock { registry in
            let stream = registry.streams[gesture.deviceID]
            return !registry.isBlocked && !registry.isStopped && registry.inputRevision == gesture.session.inputRevision && stream?.opened != nil && stream?.loss == nil
                && stream?.contact.registrationID == gesture.session.registrationID && stream?.contact.revision == gesture.session.recognitionRevision
        }
    }

    private func receiver(for device: MultitouchDevice, registration: UUID) -> @Sendable (MultitouchDevice.Frame?) -> Void {
        let (id, now) = (device.id, client.uptime())
        let sample = delivery.registry.withLock { registry -> Reading? in
            switch registry.streams[id] {
            case let stream? where stream.contact.registrationID == registration && !registry.isBlocked && !registry.isStopped:
                let sender = watch?.isCurrent == false ? nil : registry.sender(for: id)
                return Reading(
                    device: device, registrationID: registration, generation: stream.generation, receivedAt: now, policy: registry.policy, projection: registry.projection, sender: sender,
                    inputRevision: registry.inputRevision)
            default: return nil
            }
        }
        switch sample {
        case nil: return { _ in }
        case var reading?:
            let pointer = delivery.observe != nil || reading.projection.admits ? client.pointer() : nil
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

    private func answer(_ confirmation: Bool, for landing: UUID, on id: UInt64) {
        let now = client.uptime()
        delivery.registry.withLock { registry in
            registry.streams[id]?.answer(confirmation, for: landing, at: now)
            return registry.reserve(id)
        }?.schedule(on: self)
    }

    private func receive(_ frame: MultitouchDevice.Frame, reading: Reading, contact: consuming Contact) {
        let previous = contact.recognizer.lastFrame
        let event = contact.receive(frame, reading: reading)
        switch contact.recognizer.lastFrame {
        case let current? where current.timestamp != previous?.timestamp || current.number != previous?.number: break
        default: return
        }
        let id = frame.deviceID
        let outcome = delivery.registry.withLock { registry in registry.streams[id]?.commit(contact, event: event, at: reading, projection: registry.projection) }
        switch outcome {
        case nil: return
        case let outcome?:
            settle(outcome)
            switch outcome.landing {
            case let landing?:
                let lookup = client.lookup(landing.origin) { [weak self, key = landing.id] answer in self?.answer(answer, for: key, on: id) }
                delivery.registry.withLock { registry -> Task<Void, Never>? in
                    switch registry.streams[id]?.contact.landing?.id {
                    case landing.id? where registry.streams[id]?.loss == nil:
                        let prior = registry.streams[id]?.lookup
                        registry.streams[id]?.lookup = lookup
                        return prior
                    default: return lookup
                    }
                }?.cancel()
            case nil: break
            }
            switch (outcome.event, reading.policy.haptic) {
            case (let event?, let haptic?) where event.phase == .began:
                let isTracking: @Sendable () -> Bool = { [weak self] in
                    self?.delivery.registry.withLock { registry in
                        let stream = registry.streams[id]
                        return stream?.loss == nil && stream?.contact.gesture?.session.id == event.session.id
                    } == true
                }
                let actuate = isTracking() ? client.actuateHaptic : nil
                actuate?(haptic, reading.device, isTracking)
            default: break
            }
            switch delivery.observe {
            case nil: break
            case let observe?:
                let observation = delivery.registry.withLock { registry in
                    let sender = watch?.isCurrent == false ? nil : registry.sender(for: id)
                    return registry.streams[id]?.observation(for: frame, at: reading, sender: sender, watch: watch)
                }
                switch observation {
                case let observation?: observe(observation)
                case nil: break
                }
            }
        }
    }

    private func settle(_ outcome: Outcome) {
        outcome.withdrawn?.cancel()
        switch outcome.event {
        case let event? where event.phase.isTerminal: terminated(event)
        default: break
        }
        outcome.deliver?()
        outcome.close?()
        outcome.drain?.schedule(on: self)
    }
}
