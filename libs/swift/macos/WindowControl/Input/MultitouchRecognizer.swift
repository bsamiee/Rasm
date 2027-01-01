internal import Algorithms
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Keyboard
internal import MemberwiseInit
internal import Pointer
internal import Synchronization
public import Trackpad
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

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
    private struct Reading: Sendable {
        var pointer: (location: CGPoint, modifiers: Set<Modifier>)?
        let receivedAt: Duration
        let policy: MultitouchPolicy
        let projection: TrackpadGestureEvent.Projection
        let sender: GestureSender?
        let inputRevision: UInt64
        let policyRevision: UInt64
    }

    private enum Receipt: Sendable {
        case sample(MultitouchDevice.Frame?, Reading)
        case answer(UUID, Bool)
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

        func session(for event: TouchRecognizer.Event, at current: Reading, registration: UUID, revision: UInt64) -> TrackpadGestureEvent.Session? {
            let isAdmitted = isConfirmed == true && reading.inputRevision == current.inputRevision && current.projection.admits
            return (isAdmitted ? TrackpadGestureEvent.Kind(event) : nil).flatMap { kind in reading.projection.claims(kind, at: origin) }.flatMap { decision in
                current.projection.accepts(decision)
                    ? TrackpadGestureEvent.Session(
                        id: UUID(), registrationID: registration, sender: reading.sender == current.sender ? current.sender : nil, inputRevision: current.inputRevision, recognitionRevision: revision,
                        onset: reading.receivedAt, threshold: current.receivedAt, decision: decision) : nil
            }
        }
    }

    private struct Contact: Sendable {
        let registrationID: UUID
        var recognizer: TouchRecognizer
        var isRetired = false
        var revision: UInt64 = 0
        var landing: Landing?
        var lookup: Task<Void, Never>?
        var gesture: (session: TrackpadGestureEvent.Session, ring: Int)?
        var terminal: TrackpadGestureEvent?

        mutating func receive(_ frame: MultitouchDevice.Frame?, reading: Reading) -> TrackpadGestureEvent? {
            var landing = landing
            var opened: TrackpadGestureEvent.Session?
            let event: TouchRecognizer.Event?
            switch frame {
            case nil: return cancel(.gap, at: reading.receivedAt)
            case let frame?:
                event = recognizer.process(
                    frame,
                    allowsStart: { contacts in
                        landing = Landing(contacts, at: reading)
                        return landing != nil
                    },
                    admitting: { [registrationID, revision] event in
                        opened = landing?.session(for: event, at: reading, registration: registrationID, revision: revision)
                        return opened != nil
                    })
            }
            self.landing = opened == nil && recognizer.isTracking ? landing : nil
            gesture = opened.map { session in (session, 0) } ?? gesture
            return event.flatMap { event in report(event, at: reading.receivedAt, using: reading.policy) }
        }

        mutating func cancel(_ reason: TouchRecognizer.Cancellation, at now: Duration, applying configuration: TouchRecognizer.Configuration? = nil) -> TrackpadGestureEvent? {
            revision &+= 1
            landing = nil
            let event = configuration.flatMap { configuration in recognizer.configure(configuration) } ?? recognizer.cancel(reason)
            return event.flatMap { event in report(event, at: now) }
        }

        mutating func discard(_ frame: MultitouchDevice.Frame?, at now: Duration) -> TrackpadGestureEvent? {
            let cancellation = cancel(.interrupted, at: now)
            switch frame {
            case let frame?:
                _ = recognizer.process(frame, allowsStart: { _ in false }, admitting: { _ in false })
                _ = recognizer.cancel(.interrupted)
            case nil: _ = recognizer.cancel(.gap)
            }
            return cancellation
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
        let event: TrackpadGestureEvent?
        let deliver: (@Sendable () -> Void)?
        let landing: Landing?
        let withdrawn: Task<Void, Never>?
    }

    private final class DeviceSession: Sendable {
        let device: MultitouchDevice
        let registrationID = UUID()
        private let broadcast: Broadcast<InputEvent>
        private let contact: Mutex<Contact>
        private let receipts = Mutex<SerialQueue<Receipt>?>(SerialQueue(suspended: true))

        init(_ device: MultitouchDevice, configuration: TouchRecognizer.Configuration, broadcast: Broadcast<InputEvent>) {
            (self.device, self.broadcast) = (device, broadcast)
            contact = Mutex(Contact(registrationID: registrationID, recognizer: TouchRecognizer(deviceID: device.id, configuration: configuration)))
        }

        func drain(_ receipt: Receipt? = nil, on owner: MultitouchRecognizer?) {
            let first = receipts.withLock { queue in
                var owns = receipt == nil
                switch receipt {
                case let receipt?: queue?.append(receipt)
                case nil: ()
                }
                return queue?.next(&owns)
            }
            switch first {
            case let first?:
                owner?.client.schedule { [weak owner, weak self] in
                    switch self {
                    case let session?:
                        sequence(first: first) { _ in
                            var owns = true
                            return session.receipts.withLock { queue in queue?.next(&owns) }
                        }.forEach { receipt in owner?.receive(receipt, in: session) }
                    case nil: ()
                    }
                }
            case nil: ()
            }
        }

        var snapshot: Contact { contact.withLock { $0 } }
        var revision: UInt64 { contact.withLock(\.revision) }
        var claim: GestureClaim { contact.withLock { contact in GestureClaim(tracking: contact.gesture?.session.id, terminal: contact.terminal) } }

        func change(_ edit: (inout Contact) -> TrackpadGestureEvent?) -> Outcome {
            contact.withLock { contact in
                let previous = contact.landing?.id
                let event = contact.isRetired ? nil : edit(&contact)
                let isReplaced = contact.landing?.id != previous
                return Outcome(
                    event: event, deliver: event.flatMap { event in broadcast.enqueue([.trackpadGesture(event)]) }, landing: isReplaced && contact.landing?.isConfirmed == nil ? contact.landing : nil,
                    withdrawn: isReplaced ? contact.lookup.take() : nil)
            }
        }

        func retire(because reason: TouchRecognizer.Cancellation, at now: Duration) -> Outcome {
            let discarded = receipts.withLock { queue in queue.take() }
            defer { extendLifetime(discarded) }
            return change { contact in
                contact.isRetired = true
                return contact.cancel(reason, at: now)
            }
        }

        func interrupt(at now: Duration, preserving projection: TrackpadGestureEvent.Projection? = nil) -> Outcome {
            change { contact in
                let isInterrupted =
                    switch (projection, contact.gesture, contact.landing) {
                    case (nil, _, _): true
                    case (let projection?, let held?, _): !projection.accepts(held.session.decision)
                    case (let projection?, nil, let landing): landing?.remainsEligible(in: projection) == false
                    }
                return isInterrupted ? contact.cancel(.interrupted, at: now) : nil
            }
        }

        func hold(_ lookup: Task<Void, Never>, for landing: UUID) -> Task<Void, Never>? {
            contact.withLock { contact in contact.landing?.id == landing ? exchange(&contact.lookup, with: lookup) : lookup }
        }

        func answer(_ isConfirmed: Bool, for landing: UUID) {
            contact.withLock { contact in
                switch contact.landing {
                case let held? where held.id == landing && held.isConfirmed == nil: contact.landing?.isConfirmed = isConfirmed
                case .some, nil: ()
                }
            }
        }
    }

    private struct Stream: Sendable {
        let session: DeviceSession
        var opened: (senderID: UInt64?, close: @Sendable () -> Void)?
    }

    private struct Registry: Sendable {
        var policy: MultitouchPolicy
        var projection: TrackpadGestureEvent.Projection
        var streams: [UInt64: Stream] = [:]
        var policyRevision: UInt64 = 0
        var senders: [UInt64: (owner: DeviceSession, identity: GestureSender)] = [:]
        var publications = SerialQueue<[UInt64: GestureSender]>()
        var inventory: UInt64 = 0
        var isBlocked = false
        var isStopped = false
        var inputRevision: UInt64 = 0
    }

    private let client: MultitouchClient
    private let watch: DeviceWatch?
    private let broadcast: Broadcast<InputEvent>
    private let sendersChanged: @Sendable ([UInt64: GestureSender]) -> Void
    private let terminated: @Sendable (TrackpadGestureEvent) -> Void
    private let registry: Mutex<Registry>

    init(
        client: MultitouchClient, watch: DeviceWatch? = nil, policy: MultitouchPolicy = .default, broadcast: Broadcast<InputEvent> = Broadcast(), projection: TrackpadGestureEvent.Projection = .init(),
        sendersChanged: @escaping @Sendable ([UInt64: GestureSender]) -> Void = { _ in }, terminated: @escaping @Sendable (TrackpadGestureEvent) -> Void = { _ in }
    ) {
        var policy = policy
        policy.clamp()
        (self.client, self.watch, self.broadcast, self.sendersChanged, self.terminated) = (client, watch, broadcast, sendersChanged, terminated)
        registry = Mutex(Registry(policy: policy, projection: projection))
    }

    deinit { stop() }

    var activeDeviceCount: Int { registry.withLock { registry in registry.streams.values.count { stream in stream.opened != nil } } }

    // --- [DEVICES]

    func start() throws(WindowControlError) { try refresh(nil) }

    func configure(_ policy: MultitouchPolicy) throws(WindowControlError) {
        var policy = policy
        policy.clamp()
        try refresh(policy)
    }

    func stop() {
        registry.withLock { registry in registry.isStopped = true }
        retire(because: .interrupted) { _ in true }
        publish([])
    }

    func devicesChanged(_ change: HIDDiscovery.Change) {
        publish([])
        switch change {
        case .matched: ()
        case .removed:
            let attached = try? client.attachedDevices()
            retire(because: .deviceRemoved) { device in device.registryID == nil || attached?.contains { item in (item.id, item.registryID) == (device.id, device.registryID) } == false }
        }
    }

    private func refresh(_ requested: MultitouchPolicy?) throws(WindowControlError) {
        let isCurrent = watch?.evidence() ?? { true }
        let now = client.uptime()
        let (policy, cancelled) = registry.withLock { registry in
            let previous = registry.policy
            let next = requested ?? previous
            let changed =
                (previous.recognition, previous.activationRegion, previous.activationFingerCounts, previous.maximumPinchRing) != (
                    next.recognition, next.activationRegion, next.activationFingerCounts, next.maximumPinchRing
                )
            registry.policy = next
            registry.policyRevision &+= changed ? 1 : 0
            let cancelled = changed ? registry.streams.values.map { stream in stream.session.change { contact in contact.cancel(.policyChanged, at: now, applying: next.recognition) } } : []
            return (next, cancelled)
        }
        settle(cancelled)
        let listing = Result { () throws(TrackpadError) in try client.attachedDevices() }
        let listed = isCurrent() ? listing.success : nil
        let eligible = (listed ?? []).lazy.filter { device in !policy.builtInTrackpadOnly || device.isBuiltIn }.keyed(by: \.id) { _, first, next in
            switch (first.registryID, next.registryID) {
            case (nil, .some): next
            case (let current?, let candidate?) where candidate < current: next
            default: first
            }
        }
        retire(because: .deviceRemoved) { device in policy.builtInTrackpadOnly && !device.isBuiltIn || listed != nil && eligible[device.id] != device }
        let missing = registry.withLock { registry in eligible.values.filter { device in registry.streams[device.id] == nil } }.sorted { first, next in first.id < next.id }
        switch missing.first {
        case .some: publish([])
        case nil: ()
        }
        let failures = missing.map { device in WindowControlError.failure { () throws(WindowControlError) in try open(device, policy: policy, whileCurrent: isCurrent) } }
        publish(isCurrent() ? listed ?? [] : [])
        try WindowControlError(isCurrent() ? [listing.failure.map(WindowControlError.trackpad)] + failures : [])?.raise()
    }

    private func open(_ device: MultitouchDevice, policy: MultitouchPolicy, whileCurrent isCurrent: () -> Bool) throws(WindowControlError) {
        let session = DeviceSession(device, configuration: policy.recognition, broadcast: broadcast)
        let reservation = registry.withLock { registry -> UInt64? in
            switch registry.streams[device.id] {
            case nil where !registry.isStopped && registry.policy == policy && isCurrent():
                registry.streams[device.id] = Stream(session: session)
                return registry.policyRevision
            default: return nil
            }
        }
        switch reservation {
        case nil: ()
        case let revision?:
            let opening = Result { () throws(WindowControlError) in try client.startDevice(device) { [weak self] in self?.receiver(for: session) ?? { _ in } } }
            let committed = registry.withLock { registry -> DeviceSession? in
                switch registry.streams[device.id]?.session {
                case let held? where held === session:
                    let accepted = opening.success != nil && !registry.isStopped && registry.policyRevision == revision && isCurrent()
                    registry.streams[device.id] = accepted ? Stream(session: held, opened: opening.success) : nil
                    return accepted ? held : nil
                default: return nil
                }
            }
            switch committed {
            case let held?: held.drain(on: self)
            case nil:
                settle([session.retire(because: .interrupted, at: client.uptime())])
                opening.success?.close()
                try opening.failure?.raise()
            }
        }
    }

    private func retire(because reason: TouchRecognizer.Cancellation, _ isStale: (MultitouchDevice) -> Bool) {
        let now = client.uptime()
        let (retired, cancellations) = registry.withLock { registry in
            let ids = registry.streams.compactMap { id, stream in isStale(stream.session.device) ? id : nil }.sorted()
            let removed = ids.compactMap { id in registry.streams.removeValue(forKey: id) }
            return (removed, removed.map { stream in stream.session.retire(because: reason, at: now) })
        }
        settle(cancellations)
        retired.forEach { stream in stream.opened?.close() }
    }

    // --- [SENDERS]

    func claim(of sender: GestureSender) -> GestureClaim? {
        registry.withLock { registry in
            registry.senders[sender.id].flatMap { owner, identity in
                let active = identity == sender && !registry.isBlocked && !registry.isStopped && watch?.isCurrent != false
                return active && registry.streams[owner.device.id]?.session === owner ? owner.claim : nil
            }
        }
    }

    private func publish(_ listed: [MultitouchDevice]) {
        let (devices, senders) = (listed.grouped(by: \.id), listed.grouped(by: \.senderID))
        registry.withLock { registry in
            let opened = registry.streams.values.grouped { stream in stream.opened?.senderID }
            let owners = senders.compactMap { sender, matches -> (UInt64, DeviceSession)? in
                switch (sender, matches.first, opened[sender]?.first?.session) {
                case (let id?, let device?, let session?) where id != 0 && matches.count == 1 && opened[id]?.count == 1 && devices[device.id]?.count == 1 && session.device == device: (id, session)
                default: nil
                }
            }
            switch owners.count {
            case registry.senders.count where owners.allSatisfy({ id, session in registry.senders[id]?.owner === session }): break
            default:
                registry.inventory &+= 1
                let inventory = registry.inventory
                registry.senders = Dictionary(
                    uniqueKeysWithValues: owners.lazy.map { id, session in
                        let identity = GestureSender(id: id, registrationID: session.registrationID, inventory: inventory)
                        return (id, (owner: session, identity: identity))
                    })
                registry.publications.append(registry.senders.mapValues(\.identity))
            }
        }
        sequence(state: false) { owns in self.registry.withLock { registry in registry.publications.next(&owns) } }.forEach(sendersChanged)
    }

    // --- [INPUT]

    func update(_ projection: TrackpadGestureEvent.Projection, isBlocked: Bool, at now: Duration) -> (@Sendable () -> Void)? {
        let outcomes = registry.withLock { registry in
            let changed = registry.isBlocked != isBlocked || registry.projection != projection
            registry.inputRevision &+= isBlocked && !registry.isBlocked ? 1 : 0
            (registry.projection, registry.isBlocked) = (projection, isBlocked)
            return changed ? registry.streams.values.map { stream in stream.session.interrupt(at: now, preserving: isBlocked ? nil : projection) } : []
        }
        return outcomes.isEmpty ? nil : { @Sendable [self] in settle(outcomes) }
    }

    func interrupt() {
        let now = client.uptime()
        let outcomes = registry.withLock { registry in
            registry.inputRevision &+= 1
            return registry.streams.values.map { stream in stream.session.interrupt(at: now) }
        }
        settle(outcomes)
    }

    func admits(_ gesture: TrackpadGestureEvent) async -> Bool {
        await watch?.caughtUp()
        return isCurrent(gesture)
    }

    func isCurrent(_ gesture: TrackpadGestureEvent) -> Bool {
        registry.withLock { registry in
            let stream = registry.streams[gesture.deviceID]
            return !registry.isBlocked && !registry.isStopped && registry.inputRevision == gesture.session.inputRevision && stream?.opened != nil
                && stream?.session.registrationID == gesture.session.registrationID && stream?.session.revision == gesture.session.recognitionRevision
        }
    }

    private func receiver(for session: DeviceSession) -> @Sendable (MultitouchDevice.Frame?) -> Void {
        let now = client.uptime()
        var reading = registry.withLock { registry in
            var projection = registry.projection
            projection.enabled = projection.enabled && !registry.isBlocked
            let sender = session.device.senderID.flatMap { id in registry.senders[id] }
            let observed = sender?.owner === session && watch?.isCurrent != false
            return Reading(
                receivedAt: now, policy: registry.policy, projection: projection, sender: observed ? sender?.identity : nil, inputRevision: registry.inputRevision,
                policyRevision: registry.policyRevision)
        }
        reading.pointer = client.pointer()
        return { [weak self, reading] frame in session.drain(.sample(frame, reading), on: self) }
    }

    private func receive(_ receipt: Receipt, in session: DeviceSession) {
        switch receipt {
        case .answer(let id, let accepted): session.answer(accepted, for: id)
        case .sample(let frame, let reading):
            var advanced = session.snapshot
            let revision = advanced.revision
            let event = advanced.receive(frame, reading: reading)
            let outcome = registry.withLock { registry in
                session.change { contact in
                    let current =
                        registry.streams[session.device.id]?.session === session && !registry.isStopped && !registry.isBlocked && registry.inputRevision == reading.inputRevision
                        && registry.policyRevision == reading.policyRevision && contact.revision == revision
                    let admitted = event.map { event in event.phase.isTerminal || registry.projection.accepts(event.session.decision) } ?? true
                    let accepts = current && admitted && advanced.landing?.remainsEligible(in: registry.projection) != false
                    contact = accepts ? advanced : contact
                    return accepts ? event : contact.discard(frame, at: reading.receivedAt)
                }
            }
            settle([outcome])
            switch outcome.landing {
            case let landing?:
                let lookup = client.lookup(landing.origin) { [weak self, weak session, id = landing.id] answer in session?.drain(.answer(id, answer), on: self) }
                session.hold(lookup, for: landing.id)?.cancel()
            case nil: ()
            }
            switch (outcome.event, reading.policy.haptic) {
            case (let event?, let haptic?) where event.phase == .began:
                let isTracking: @Sendable () -> Bool = { [weak self, weak session] in self?.isCurrent(event) == true && session?.claim.tracking == event.session.id }
                let actuate = isTracking() ? client.actuateHaptic : nil
                actuate?(haptic, session.device, isTracking)
            default: ()
            }
        }
    }

    private func settle(_ outcomes: [Outcome]) {
        outcomes.forEach { outcome in outcome.withdrawn?.cancel() }
        outcomes.compactMap(\.event).filter(\.phase.isTerminal).forEach(terminated)
        outcomes.forEach { outcome in outcome.deliver?() }
    }
}
