internal import Algorithms
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Keyboard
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

public struct MultitouchPolicy: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var recognition = TouchRecognizer.Configuration()
    public var maximumPinchRing = 32
    public var haptic: MultitouchDevice.Haptic? = .alignment
    public var builtInTrackpadOnly = false
    public var activationRegion = GestureActivationRegion.anywhere

    public init() {}

    mutating func clamp() {
        maximumPinchRing = min(max(1, maximumPinchRing), Int.max / 4)
        recognition.swipeThreshold = max(0.005, recognition.swipeThreshold)
        recognition.pinchThreshold = max(0.01, recognition.pinchThreshold)
        recognition.rotationThresholdRadians = max(0.02, recognition.rotationThresholdRadians)
        recognition.axisLockThreshold = max(0.005, recognition.axisLockThreshold)
        recognition.maxContactMajorAxis = max(1, recognition.maxContactMajorAxis)
        recognition.edgeExclusionMargin = min(max(0, recognition.edgeExclusionMargin), 0.25)
        recognition.requiredStabilityFrames = max(1, recognition.requiredStabilityFrames)
    }
}

struct MultitouchClient: Sendable {
    var attachedDevices: @Sendable () throws(TrackpadError) -> [MultitouchDevice] = { () throws(TrackpadError) in throw .unavailable }

    var startDevice:
        @Sendable (MultitouchDevice, @escaping @Sendable () -> @Sendable (MultitouchDevice.Frame?) -> Void) throws(WindowControlError) -> (senderID: UInt64?, close: @Sendable () -> Void) = {
            _, _ throws(WindowControlError) in throw .trackpad(.unavailable)
        }

    var actuateHaptic: @Sendable (MultitouchDevice.Haptic, MultitouchDevice, @escaping @Sendable () -> Bool) -> Void = { _, _, _ in }
    var confirms: @Sendable (TrackpadGestureEvent.Origin) async -> Bool = { _ in false }
    var uptime: @Sendable () -> Duration = EventTapClient.live.uptime
    var pointer: @Sendable () -> (location: CGPoint, modifiers: Set<Modifier>)? = { nil }

    static func live(confirming confirms: @escaping @Sendable (TrackpadGestureEvent.Origin) async -> Bool) -> Self {
        Self(
            attachedDevices: MultitouchDevice.attached,
            startDevice: { device, makeReceiver throws(WindowControlError) in
                let subscription = try WindowControlError.catching { try device.subscribe(makeReceiver: makeReceiver) }
                return (subscription.senderID, subscription.cancel)
            },
            actuateHaptic: { haptic, device, isCurrent in
                do throws(TrackpadError) {
                    let outcome = try device.actuate(haptic, allowingFallback: isCurrent)
                    Logger().debug("Trackpad feedback: \(String(describing: outcome))")
                } catch { Logger().error("Trackpad feedback failed: \(error.localizedDescription)") }
            }, confirms: confirms, pointer: { CGEvent(source: nil).map { event in (event.location, event.flags.modifiers) } })
    }
}

struct GestureClaim: Sendable {
    let tracking: UUID?
    let terminal: TrackpadGestureEvent?
}

final class MultitouchRecognizer: Sendable {
    private struct Reading: Sendable {
        let location: CGPoint?
        let modifiers: Set<Modifier>
        let receivedAt: Duration
        let policy: MultitouchPolicy
        let projection: TrackpadGestureEvent.Projection
        let sender: GestureSender?
        let inputRevision: UInt64
    }

    private struct Landing: Sendable {
        let id = UUID()
        let origin: TrackpadGestureEvent.Origin
        let reading: Reading
        var isConfirmed: Bool

        init?(_ contacts: [MultitouchContact], at reading: Reading) {
            let region = contacts.count == 2 ? reading.policy.activationRegion : .anywhere
            switch reading.location.flatMap({ location in reading.projection.origin(at: location, modifiers: reading.modifiers, region: region) }) {
            case let origin?: (self.origin, self.reading, isConfirmed) = (origin, reading, region == .anywhere)
            case nil: return nil
            }
        }

        func decision(for event: TouchRecognizer.Event, at current: Reading) -> TrackpadGestureEvent.Decision? {
            let isAdmitted = isConfirmed && reading.inputRevision == current.inputRevision && current.projection.admits
            return (isAdmitted ? TrackpadGestureEvent.Kind(event) : nil).flatMap { kind in reading.projection.claims(kind, at: origin) }.flatMap { decision in
                current.projection.accepts(decision) ? decision : nil
            }
        }
    }

    private struct Contact: Sendable {
        let registrationID: UUID
        var recognizer: TouchRecognizer
        var isRetired = false
        var landing: Landing?
        var lookup: Task<Void, Never>?
        var gesture: (session: TrackpadGestureEvent.Session, ring: Int)?
        var terminal: TrackpadGestureEvent?

        mutating func receive(_ frame: MultitouchDevice.Frame?, reading: Reading) -> TrackpadGestureEvent? {
            var landing = landing
            var decision: TrackpadGestureEvent.Decision?
            let event =
                frame.map { frame in
                    recognizer.process(
                        frame,
                        allowsStart: { contacts in
                            landing = Landing(contacts, at: reading)
                            return landing != nil
                        },
                        admitting: { event in
                            decision = landing?.decision(for: event, at: reading)
                            return decision != nil
                        })
                } ?? recognizer.cancel(.gap)
            let opened = landing.flatMap { landing in
                decision.map { decision in
                    TrackpadGestureEvent.Session(
                        id: UUID(), registrationID: registrationID, sender: landing.reading.sender == reading.sender ? reading.sender : nil, inputRevision: reading.inputRevision,
                        onset: landing.reading.receivedAt, threshold: reading.receivedAt, decision: decision)
                }
            }
            self.landing = opened == nil && !recognizer.contacts.isEmpty ? landing : nil
            gesture = opened.map { session in (session, 0) } ?? gesture
            return event.flatMap { event in report(event, at: reading.receivedAt, using: reading.policy) }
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

        init(_ device: MultitouchDevice, configuration: TouchRecognizer.Configuration, broadcast: Broadcast<InputEvent>) {
            (self.device, self.broadcast) = (device, broadcast)
            contact = Mutex(Contact(registrationID: registrationID, recognizer: TouchRecognizer(deviceID: device.id, configuration: configuration)))
        }

        var claim: GestureClaim { contact.withLock { contact in GestureClaim(tracking: contact.gesture?.session.id, terminal: contact.terminal) } }

        func change(_ edit: (inout Contact) -> TrackpadGestureEvent?) -> Outcome {
            contact.withLock { contact in
                let previous = contact.landing?.id
                let event = contact.isRetired ? nil : edit(&contact)
                let isReplaced = contact.landing?.id != previous
                return Outcome(
                    event: event, deliver: broadcast.enqueue([event].compactMap(\.self).map(InputEvent.trackpadGesture)),
                    landing: isReplaced && contact.landing?.isConfirmed == false ? contact.landing : nil, withdrawn: isReplaced ? contact.lookup.take() : nil)
            }
        }

        func change(at now: Duration, _ edit: (inout TouchRecognizer) -> TouchRecognizer.Event?) -> Outcome {
            change { contact in edit(&contact.recognizer).flatMap { event in contact.report(event, at: now) } }
        }

        func retire(because reason: TouchRecognizer.Cancellation, at now: Duration) -> Outcome {
            change { contact in
                (contact.isRetired, contact.landing) = (true, nil)
                return contact.recognizer.cancel(reason).flatMap { event in contact.report(event, at: now) }
            }
        }

        func interrupt(at now: Duration, unless isAccepted: (TrackpadGestureEvent.Decision) -> Bool = { _ in false }) -> Outcome {
            change { contact in
                let isInterrupted = contact.gesture.map { held in !isAccepted(held.session.decision) } == true
                return isInterrupted ? contact.recognizer.cancel(.interrupted).flatMap { event in contact.report(event, at: now) } : nil
            }
        }

        func hold(_ lookup: Task<Void, Never>, for landing: UUID) -> Task<Void, Never>? {
            contact.withLock { contact in contact.landing?.id == landing ? exchange(&contact.lookup, with: lookup) : lookup }
        }

        func answer(_ isConfirmed: Bool, for landing: UUID) {
            contact.withLock { contact in
                switch contact.landing {
                case let held? where held.id == landing: contact.landing?.isConfirmed = isConfirmed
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
        var streams: [MultitouchDevice: Stream] = [:]
        var senders: [UInt64: GestureSender] = [:]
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
        publish([:])
    }

    func devicesChanged(_ change: HIDDiscovery.Change) {
        publish([:])
        let isRemoval =
            switch change {
            case .removed: true
            case .matched: false
            }
        let attached = isRemoval ? (try? client.attachedDevices()) ?? [] : []
        retire(because: .deviceRemoved) { device in isRemoval && (device.registryID == nil || !attached.contains(device)) }
    }

    private func refresh(_ requested: MultitouchPolicy?) throws(WindowControlError) {
        let isCurrent = watch?.evidence() ?? { true }
        let (policy, changesRules) = registry.withLock { registry in
            let previous = registry.policy
            registry.policy = requested ?? previous
            return (registry.policy, (previous.activationRegion, previous.maximumPinchRing) != (registry.policy.activationRegion, registry.policy.maximumPinchRing))
        }
        let listing = Result { () throws(TrackpadError) in try client.attachedDevices() }
        let listed = isCurrent() ? listing.success : nil
        let eligible = (listed ?? []).filter { device in !policy.builtInTrackpadOnly || device.isBuiltIn }.sorted { lhs, rhs in (lhs.registryID ?? .max, lhs.id) < (rhs.registryID ?? .max, rhs.id) }
            .uniqued(on: \.id).sorted(using: KeyPathComparator(\.id))
        retire(because: .deviceRemoved) { device in policy.builtInTrackpadOnly && !device.isBuiltIn || listed != nil && !eligible.contains(device) }
        let (now, held) = (client.uptime(), registry.withLock(\.streams))
        settle(held.values.map { stream in stream.session.change(at: now) { recognizer in recognizer.configure(policy.recognition) ?? (changesRules ? recognizer.cancel(.policyChanged) : nil) } })
        let failures = eligible.filter { device in held[device] == nil }.map { device in
            WindowControlError.failure { () throws(WindowControlError) in try open(device, policy: policy, whileCurrent: isCurrent) }
        }
        publish(isCurrent() ? claims(among: listed ?? []) : [:])
        try WindowControlError([isCurrent() ? listing.failure.map(WindowControlError.trackpad) : nil] + failures)?.raise()
    }

    private func open(_ device: MultitouchDevice, policy: MultitouchPolicy, whileCurrent isCurrent: () -> Bool) throws(WindowControlError) {
        let session = DeviceSession(device, configuration: policy.recognition, broadcast: broadcast)
        registry.withLock { registry in registry.streams[device] = registry.isStopped ? nil : Stream(session: session) }
        do throws(WindowControlError) {
            let opened = try client.startDevice(device) { [weak self] in self?.receiver(for: session) ?? { _ in } }
            let isListed = isCurrent()
            let unclaimed = registry.withLock { registry -> (@Sendable () -> Void)? in
                switch registry.streams[device] {
                case let held? where isListed && held.session === session:
                    registry.streams[device]?.opened = opened
                    return nil
                case .some, nil: return opened.close
                }
            }
            switch unclaimed {
            case let close?: withdraw(session, closing: close)
            case nil: ()
            }
        } catch {
            withdraw(session)
            throw error
        }
    }

    private func withdraw(_ session: DeviceSession, closing close: (@Sendable () -> Void)? = nil) {
        registry.withLock { registry in registry.streams = registry.streams.filter { _, stream in stream.session !== session } }
        settle([session.retire(because: .interrupted, at: client.uptime())])
        close?()
    }

    private func retire(because reason: TouchRecognizer.Cancellation, _ isStale: (MultitouchDevice) -> Bool) {
        let retired = registry.withLock { registry in
            let stale = registry.streams.filter { device, _ in isStale(device) }
            registry.streams = registry.streams.filter { device, _ in stale[device] == nil }
            return stale.values.sorted { lhs, rhs in lhs.session.device.id < rhs.session.device.id }
        }
        let now = client.uptime()
        settle(retired.map { stream in stream.session.retire(because: reason, at: now) })
        retired.forEach { stream in stream.opened?.close() }
    }

    // --- [SENDERS]

    func claim(of sender: GestureSender) -> GestureClaim? {
        let isCurrent = watch?.isCurrent ?? true
        let stream = registry.withLock { registry in
            isCurrent && registry.senders[sender.id] == sender ? registry.streams.values.first { stream in stream.session.registrationID == sender.registrationID } : nil
        }
        return stream?.session.claim
    }

    private func claims(among listed: [MultitouchDevice]) -> [UInt64: UUID] {
        let streams = registry.withLock(\.streams).values
        let opened = Dictionary(grouping: streams.filter { stream in stream.opened?.senderID != nil }) { stream in stream.opened?.senderID ?? 0 }
        let (devices, senders) = (listed.grouped(by: \.id), listed.grouped(by: \.senderID))
        return opened.compactMapKeyedValues { sender, streams -> UUID? in
            streams.first.flatMap { stream -> UUID? in
                let device = stream.session.device
                let owners: [Int?] = [streams.count, devices[device.id]?.count, senders[sender]?.count]
                let isOnly = owners.allSatisfy { count in count == 1 }
                return isOnly && sender != 0 && device.senderID == sender ? stream.session.registrationID : nil
            }
        }
    }

    private func publish(_ claims: [UInt64: UUID]) {
        let changed = registry.withLock { registry -> [UInt64: GestureSender]? in
            let isChanged = registry.senders.mapValues(\.registrationID) != claims
            registry.inventory &+= isChanged ? 1 : 0
            let inventory = registry.inventory
            registry.senders = isChanged ? claims.mapKeyedValues { sender, registration in GestureSender(id: sender, registrationID: registration, inventory: inventory) } : registry.senders
            return isChanged ? registry.senders : nil
        }
        switch changed {
        case let senders?: sendersChanged(senders)
        case nil: ()
        }
    }

    // --- [INPUT]

    func update(_ projection: TrackpadGestureEvent.Projection, isBlocked: Bool) {
        let streams = registry.withLock { registry in
            registry.inputRevision &+= isBlocked && !registry.isBlocked ? 1 : 0
            (registry.projection, registry.isBlocked) = (projection, isBlocked)
            return registry.streams
        }
        let now = client.uptime()
        settle(streams.values.map { stream in stream.session.interrupt(at: now) { decision in !isBlocked && projection.accepts(decision) } })
    }

    func interrupt() {
        let streams = registry.withLock { registry in
            registry.inputRevision &+= 1
            return registry.streams
        }
        let now = client.uptime()
        settle(streams.values.map { stream in stream.session.interrupt(at: now) })
    }

    func admits(_ gesture: TrackpadGestureEvent) async -> Bool {
        await watch?.caughtUp()
        return isCurrent(gesture)
    }

    func isCurrent(_ gesture: TrackpadGestureEvent) -> Bool {
        registry.withLock { registry in
            !registry.isBlocked && registry.inputRevision == gesture.session.inputRevision
                && registry.streams.values.contains { stream in stream.session.registrationID == gesture.session.registrationID }
        }
    }

    private func receiver(for session: DeviceSession) -> @Sendable (MultitouchDevice.Frame?) -> Void {
        let (now, isObserved) = (client.uptime(), watch?.isCurrent ?? true)
        let (policy, projection, sender, inputRevision) = registry.withLock { registry in
            var projection = registry.projection
            projection.enabled = projection.enabled && !registry.isBlocked
            let sender = isObserved ? registry.senders.values.first { sender in sender.registrationID == session.registrationID } : nil
            return (registry.policy, projection, sender, registry.inputRevision)
        }
        let pointer = client.pointer()
        let reading = Reading(location: pointer?.location, modifiers: pointer?.modifiers ?? [], receivedAt: now, policy: policy, projection: projection, sender: sender, inputRevision: inputRevision)
        return { [weak self] frame in
            let outcome = session.change { contact in contact.receive(frame, reading: reading) }
            self?.settle([outcome])
            switch outcome.landing {
            case let landing?: self?.confirm(landing, in: session)
            case nil: ()
            }
            let isTracking: @Sendable () -> Bool = { [opened = outcome.event?.session.id] in opened.map { id in session.claim.tracking == id } == true }
            switch (outcome.event?.phase, reading.policy.haptic) {
            case (.began?, let haptic?) where isTracking(): self?.client.actuateHaptic(haptic, session.device, isTracking)
            default: ()
            }
        }
    }

    private func confirm(_ landing: Landing, in session: DeviceSession) {
        let lookup = Task { [client] in session.answer(await client.confirms(landing.origin), for: landing.id) }
        session.hold(lookup, for: landing.id)?.cancel()
    }

    private func settle(_ outcomes: [Outcome]) {
        outcomes.forEach { outcome in outcome.withdrawn?.cancel() }
        outcomes.compactMap(\.event).filter(\.phase.isTerminal).forEach(terminated)
        outcomes.forEach { outcome in outcome.deliver?() }
    }
}
