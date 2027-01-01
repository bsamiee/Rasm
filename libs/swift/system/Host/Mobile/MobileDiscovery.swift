internal import Concurrency
internal import CoreFoundation
internal import Darwin
internal import Encoding
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

actor MobileDiscovery {
    private struct Entry: Sendable {
        var device: MobileDevice
        let connection: MobileConnection

        init(_ original: AMDevice, owned: sending AMDevice, udid: String) {
            let connection = MobileConnection(owned, key: ObjectIdentifier(original))
            self.connection = connection
            device = MobileDevice(
                attachment: .init(connection: connection), udid: udid, interface: .init(original.interfaceType), pairedCompanionUDID: original.copyPairedCompanion()?.identifier,
                pairedWatchUDID: original.copyPairedWatch()?.identifier)
        }

        func replacing(_ previous: Self?) -> (current: Self, retired: MobileConnection?) {
            switch previous {
            case var current? where current.device.udid == device.udid && current.device.interface == device.interface:
                current.device.pairedCompanionUDID = device.pairedCompanionUDID
                current.device.pairedWatchUDID = device.pairedWatchUDID
                return (current, nil)
            default: return (self, previous?.connection)
            }
        }
    }

    private enum Change: Sendable {
        case attached(Entry)
        case detached(ObjectIdentifier)
        case idle
        case ended
        case failed(HostError)

        init(_ event: AMDeviceEvent, device: AMDevice?) {
            switch (event, device) {
            case (.unsubscribed, _): self = .ended
            case (.disconnected, let device?): self = .detached(ObjectIdentifier(device))
            case (.connected, let device?), (.paired, let device?):
                switch (device.identifier, device.copy()) {
                case (let udid?, let copy?): self = .attached(Entry(device, owned: copy, udid: udid))
                default: self = .failed(.absent(.mobileDevices))
                }
            case (_, nil): self = .failed(.absent(.mobileDevices))
            default: self = .failed(.unrecognized(.mobileDevices, String(event.rawValue)))
            }
        }
    }

    @safe private struct Subscription: ~Sendable {
        let token: OpaquePointer
        let events: Worker<Change>
        let callback: CallbackRegistry<Worker<Change>>.Registration

        func close() throws(HostError) {
            defer { callback.cancel() }
            try HostQuery.mobileDevices.checkMobile(unsafe AMDevice.unsubscribe(token))
        }
    }

    static let shared = Task { await MobileDiscovery(thread: DedicatedRunLoopThread(name: String(reflecting: MobileDiscovery.self))) }
    private static let callbacks = CallbackRegistry<Worker<Change>>()

    private nonisolated let thread: DedicatedRunLoopThread
    private var subscription: Subscription?
    private var attachments: [ObjectIdentifier: Entry] = [:]
    private var updates = Broadcast<Result<[MobileDevice], HostError>>()
    private var pendingFailure: HostError?

    private init(thread: DedicatedRunLoopThread) { self.thread = thread }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe thread.asUnownedSerialExecutor() }

    private var inventory: [MobileDevice] { attachments.values.map(\.device).sorted { left, right in (left.udid, left.id) < (right.udid, right.id) } }

    func identify(_ identity: MobileDevice.Identity, request: MobileRequest) throws(HostError) -> MobileDevice {
        try request.admit()
        let key = request.connection.key
        var attachment = try request.query.require(attachments[key])
        try HostError.require(attachment.connection === request.connection, .absent(request.query))
        attachment.device.identity = identity
        publish(attachment, for: key)
        return attachment.device
    }

    private func publish(_ attachment: Entry?, for key: ObjectIdentifier) {
        let previous = exchange(&attachments[key], with: attachment)
        updates.enqueue(previous?.device == attachment?.device ? [] : [.success(inventory)])?()
    }

    // --- [OBSERVATION] -----------------------------------------------------------------

    func report(_ failure: HostError) {
        switch subscription {
        case .some where updates.hasSubscribers: updates.yield(.failure(failure))
        default: pendingFailure = HostError([pendingFailure, failure])
        }
    }

    func observe() -> AsyncStream<Result<[MobileDevice], HostError>> {
        let pending = pendingFailure.take().map { [Result<[MobileDevice], HostError>.failure($0)] } ?? []
        let source = updates
        let events = subscription?.events ?? Worker<Change> { [self] change in receive(change, from: source) }
        let stream = source.stream(initial: subscription == nil ? pending : pending + [.success(inventory)]) { { @Sendable in events.yield(.idle) } }
        switch subscription {
        case nil:
            do throws(HostError) {
                try subscribe(events)
                source.yield(.success(inventory))
            } catch { end(with: error) }
        case .some: break
        }
        return stream
    }

    private func subscribe(_ events: Worker<Change>) throws(HostError) {
        let query = HostQuery.mobileDevices
        try HostError.require(AMDevice.isAvailable(), .unsupported(query))
        let callback = Self.callbacks.register(events)
        let options = ["NotificationOptionSearchForPairedDevices": true, "NotificationOptionEnableUSBMux": true] as CFDictionary
        var status: Int32 = KERN_SUCCESS
        let token = unsafe AMDevice.subscribe(
            { notification, context in unsafe MobileDiscovery.callbacks[context]?.yield(Change(notification.pointee.event, device: notification.pointee.device?.takeUnretainedValue())) },
            context: callback.context, options: options, status: &status)
        try query.checkMobile(status)
        subscription = try unsafe Subscription(token: query.require(token), events: events, callback: callback)
    }

    private func receive(_ change: Change, from source: Broadcast<Result<[MobileDevice], HostError>>) {
        switch change {
        case _ where updates !== source: return
        case .attached(let incoming):
            let key = incoming.connection.key
            let (current, retired) = incoming.replacing(attachments[key])
            retired?.detached.resolve()
            publish(current, for: key)
        case .detached(let key):
            attachments[key]?.connection.detached.resolve()
            publish(nil, for: key)
        case .failed(let error): report(error)
        case .idle where !source.hasSubscribers: end(with: nil)
        case .ended:
            subscription.take()?.callback.cancel()
            end(with: .absent(.mobileDevices))
        case .idle: break
        }
    }

    private func end(with error: HostError?) {
        let source = exchange(&updates, with: Broadcast())
        let closing = subscription.take()
        exchange(&attachments, with: [:]).values.forEach { $0.connection.detached.resolve() }
        let failure = HostError.failure { () throws(HostError) in try closing?.close() }
        switch error {
        case let error?: source.yield(.failure(error.adding([failure])))
        case nil: pendingFailure = HostError([pendingFailure, failure])
        }
        source.finish()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AMDevice { fileprivate var identifier: String? { (copyIdentifier() as String?).flatMap { $0.isEmpty ? nil : $0 } } }
