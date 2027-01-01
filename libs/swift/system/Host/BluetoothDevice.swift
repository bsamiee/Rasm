internal import AsyncAlgorithms
internal import Concurrency
internal import Dispatch
internal import Encoding
internal import Foundation
internal import IOBluetooth
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct BluetoothDevice: Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String?
    public let isConnected: Bool
}

extension BluetoothDevice {
    public static func paired() async throws(HostError) -> [Self] { try await BluetoothLinks.shared.inventory() }
    public static func linkChanges() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable { PerIterator { BluetoothLinks.shared.linkChanges() } }

    public func setConnected(_ connected: Bool, until deadline: ContinuousClock.Instant) async throws(HostError) -> Self {
        try await BluetoothLinks.shared.setConnected(connected, id, until: deadline, clock: ContinuousClock())
    }
}

actor BluetoothLinks {
    final class Observer: NSObject, Sendable {
        private struct Coverage: Sendable {
            var registrations: [ObjectIdentifier: String?] = [:]
            var invalidated: Set<String>? = []
            var revision: UInt64 = 0

            mutating func invalidate(_ address: String?) {
                revision &+= 1
                switch address {
                case let address?: _ = invalidated?.insert(address)
                case nil: invalidated = nil
                }
            }
        }

        let changes = Broadcast<Void>()
        private let coverage = Mutex(Coverage())

        func observe(_ token: IOBluetoothUserNotification, address: String? = nil, cleanup: @escaping () -> Void = {}) -> Subscription {
            let id = ObjectIdentifier(token)
            _ = coverage.withLock { $0.registrations.updateValue(address, forKey: id) }
            return Subscription { [self] in
                coverage.withLock { $0.registrations[id] = nil }
                token.unregister()
                cleanup()
            }
        }

        @objc func linkChanged(_ token: IOBluetoothUserNotification, device _: IOBluetoothDevice) { invalidate(from: ObjectIdentifier(token)) }

        func invalidate(_ address: String? = nil, from token: ObjectIdentifier? = nil) {
            coverage.withLock { held in
                let affected: String?? =
                    switch token {
                    case let token?: held.registrations[token]
                    case nil: .some(address)
                    }
                return affected.map { address in
                    held.invalidate(address)
                    return changes
                }
            }?.yield(())
        }

        func pending() -> Set<String>? { coverage.withLock { exchange(&$0.invalidated, with: []) } }
        var revision: UInt64 { coverage.withLock(\.revision) }

        func admit(_ revision: UInt64, remaining: Duration, query: HostQuery) throws(HostError) -> BluetoothHCIPageTimeout? {
            try coverage.withLock { held throws(HostError) in
                try HostError.checkCancellation()
                try HostError.require(remaining > .zero, .timedOut(query))
                return held.revision == revision ? BluetoothLinks.pageTimeout(for: remaining) : nil
            }
        }
    }

    final class Subscription {
        private let end: () -> Void

        init(end: @escaping () -> Void) { self.end = end }

        deinit { end() }
    }

    struct Calls: Sendable {
        var paired: @Sendable ([ObjectIdentifier: String]) throws(HostError) -> [(id: String, device: AnyObject)] = { reserved throws(HostError) in
            let devices: [IOBluetoothDevice] = try HostQuery.bluetooth.decode(IOBluetoothDevice.pairedDevices() ?? [])
            return try devices.map { device throws(HostError) -> (String, AnyObject)? in
                switch reserved[ObjectIdentifier(device)] {
                case let address?: (address, device)
                case nil where device.isPaired(): (try HostQuery.bluetooth.require(device.addressString), device)
                case nil: nil
                }
            }.compactMap(\.self)
        }

        var read: @Sendable (String) -> BluetoothDevice = { id in
            let device = IOBluetoothDevice(addressString: id)
            return BluetoothDevice(id: id, name: device?.name, isConnected: device?.isConnected() == true)
        }

        var connections: @Sendable (Observer) -> Subscription? = { observer in
            IOBluetoothDevice.register(forConnectNotifications: observer, selector: #selector(Observer.linkChanged(_:device:))).map { token -> Subscription in
                let id = ObjectIdentifier(token)
                let power = [Notification.Name.IOBluetoothHostControllerPoweredOff, .IOBluetoothHostControllerPoweredOn].map { name in
                    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in observer.invalidate(from: id) }
                }
                return observer.observe(token) { power.forEach { token in NotificationCenter.default.removeObserver(token) } }
            }
        }

        var disconnection: @Sendable (String, Observer) -> Subscription? = { id, observer in
            let token: IOBluetoothUserNotification? = IOBluetoothDevice(addressString: id)?.register(forDisconnectNotification: observer, selector: #selector(Observer.linkChanged(_:device:)))
            return token.map { token in observer.observe(token, address: id) }
        }

        var link: @Sendable (String, ObjectIdentifier, Bool, () throws(HostError) -> BluetoothHCIPageTimeout?) throws(HostError) -> IOReturn? = { id, identity, connected, admit throws(HostError) in
            let query = HostQuery.bluetoothDevice(id)
            let paired: [IOBluetoothDevice] = try HostQuery.bluetooth.decode(IOBluetoothDevice.pairedDevices() ?? [])
            let matches = paired.filter { ObjectIdentifier($0) == identity }
            let device = try query.require(matches.count == 1 ? matches.first : nil)
            try HostError.require(device.isPaired() && device.addressString == id, .absent(query))
            return try device.isConnected() == connected
                ? nil : admit().map { timeout in connected ? device.openConnection(nil, withPageTimeout: timeout, authenticationRequired: false) : device.closeConnection() }
        }
    }

    private struct Held: Sendable { weak let links: BluetoothLinks? }

    private static let observer = Observer()
    private static let held = Mutex(Held(links: nil))

    private let observer: Observer
    private let calls: Calls
    private let locks = AsyncLock(keyedBy: String.self)
    private let executor = RunLoopExecutor()
    private var connections: Subscription?
    private var disconnections: [String: Subscription] = [:]
    private var busy: [String: (snapshot: BluetoothDevice, device: AnyObject, released: Deferred<Void, Never>)] = [:]

    init(_ calls: Calls, observer: Observer = Observer()) { (self.calls, self.observer) = (calls, observer) }

    isolated deinit { (connections, disconnections) = (nil, [:]) }

    static var shared: BluetoothLinks {
        held.withLock { held in
            let links = held.links ?? BluetoothLinks(Calls(), observer: observer)
            held = Held(links: links)
            return links
        }
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe executor.asUnownedSerialExecutor() }

    // --- [READINGS]

    private func pairings(observing: Bool, matching: (id: String, identity: ObjectIdentifier)? = nil) throws(HostError) -> [String: AnyObject] {
        try HostError.checkCancellation()
        connections = observing ? connections ?? calls.connections(observer) : connections
        let reserved = Dictionary(busy.map { id, held in (ObjectIdentifier(held.device), id) }) { first, _ in first }
        let rows = try calls.paired(reserved)
        let devices = Dictionary(rows.map { ($0.id, $0.device) }) { first, _ in first }
        try HostError.require(devices[""] == nil && devices.count == rows.count, .unsupported(.bluetooth))
        switch matching {
        case (let id, let identity)?: try HostError.require(devices[id].map(ObjectIdentifier.init) == identity, .absent(.bluetoothDevice(id)))
        case nil: break
        }
        try HostError.require(!observing || connections != nil, .absent(.bluetooth))
        disconnections = try observing ? watching(devices.keys.sorted()) : disconnections
        return devices
    }

    func inventory(observing: Bool = false) async throws(HostError) -> [BluetoothDevice] {
        while !observing, await busy.values.first?.released.outcome() != nil { try HostError.checkCancellation() }
        let devices = try pairings(observing: observing).keys.sorted().map { id in busy[id]?.snapshot ?? calls.read(id) }
        try HostError.checkCancellation()
        return devices
    }

    nonisolated func linkChanges() -> some AsyncSequence<Result<[BluetoothDevice], HostError>, Never> & Sendable {
        observer.changes.stream(bufferingPolicy: .bufferingNewest(1)).readings { [self] in await Result { () async throws(HostError) in try await inventory(observing: true) } }
    }

    private func reading(of id: String, matching identity: ObjectIdentifier, observing: Bool = false) throws(HostError) -> BluetoothDevice {
        _ = try pairings(observing: observing, matching: (id, identity))
        return calls.read(id)
    }

    private func watching(_ addresses: [String]) throws(HostError) -> [String: Subscription] {
        disconnections = observer.pending().map { affected in disconnections.filter { address, _ in !affected.contains(address) } } ?? [:]
        let subscriptions = try addresses.map { id throws(HostError) -> (String, Subscription)? in
            switch busy[id] {
            case .some: return disconnections[id].map { (id, $0) }
            case nil:
                let connected = calls.read(id).isConnected
                let subscription = connected ? disconnections[id] ?? calls.disconnection(id, observer) : nil
                try HostError.require(!connected || subscription != nil || !calls.read(id).isConnected, .absent(.bluetoothDevice(id)))
                return subscription.map { (id, $0) }
            }
        }
        return Dictionary(uniqueKeysWithValues: subscriptions.compactMap(\.self))
    }

    // --- [REQUESTS]

    nonisolated func setConnected<C: Clock<Duration>>(_ connected: Bool, _ id: String, until deadline: C.Instant, clock: C) async throws(HostError) -> BluetoothDevice {
        let query = HostQuery.bluetoothDevice(id)
        let submission = Deferred<(status: IOReturn, reading: Result<BluetoothDevice, HostError>), Never>()
        do throws(HostError) {
            let settled = try await Task.withDeadline(at: deadline, clock: clock) { [self] () async throws(HostError) in
                try await locks.withLock(for: id) { () async throws(HostError) in
                    try await confirming(connected, id, until: deadline, clock: clock) { status, reading in submission.resolve((status, reading)) }
                }
            }
            try HostError.checkCancellation()
            return try HostError.require(settled, or: .timedOut(query))
        } catch {
            let (code, reading) = try HostError.require(submission.result?.get(), or: error)
            let status = MachStatus(code)
            let cause = error == .mach(query, status) || error == reading.failure ? nil : error
            throw HostError.bluetoothLink(address: id, requested: connected, status: status, readBack: reading).adding([cause])
        }
    }

    static func pageTimeout(for remaining: Duration) -> BluetoothHCIPageTimeout {
        let slot = Duration.microseconds(625)
        let budget = min(max(.zero, remaining), slot * Int(BluetoothHCIPageTimeout.max))
        let whole = Int(budget / slot)
        return BluetoothHCIPageTimeout(whole + (slot * whole < budget ? 1 : 0))
    }

    private func confirming<C: Clock<Duration>>(
        _ connected: Bool, _ id: String, until deadline: C.Instant, clock: C, record: @Sendable (IOReturn, Result<BluetoothDevice, HostError>) -> Void
    ) async throws(HostError) -> BluetoothDevice {
        let query = HostQuery.bluetoothDevice(id)
        let device = try query.require(pairings(observing: false)[id])
        defer { extendLifetime(device) }
        let identity = ObjectIdentifier(device)
        let initial = calls.read(id)
        switch initial.isConnected {
        case connected: return initial
        default: break
        }
        let wakes = observer.changes.stream(bufferingPolicy: .bufferingNewest(1))
        var turns = chain([()].async, wakes).makeAsyncIterator()
        var submitted: IOReturn?
        do throws(HostError) {
            while await turns.next(isolation: self) != nil {
                let revision = observer.revision
                let current = try reading(of: id, matching: identity, observing: true)
                try HostError.checkCancellation()
                switch (current.isConnected, submitted) {
                case (connected, _):
                    submitted.map { record($0, .success(current)) }
                    return current
                case (_, .some): continue
                case (_, nil):
                    busy[id] = (current, device, Deferred())
                    defer {
                        busy.removeValue(forKey: id)?.released.resolve()
                        observer.changes.yield(())
                    }
                    let status = try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated), isolation: nil) { @Sendable [calls, observer] () async throws(HostError) in
                        try calls.link(id, identity, connected) { () throws(HostError) in try observer.admit(revision, remaining: clock.now.duration(to: deadline), query: query) }
                    }
                    submitted = status
                    try status.map(query.check)
                }
            }
            throw .cancelled
        } catch {
            submitted.map { status in record(status, withTaskCancellationShield { Result { () throws(HostError) in try reading(of: id, matching: identity) } }) }
            throw error
        }
    }
}

private final class RunLoopExecutor: SerialExecutor {
    private let thread = DedicatedRunLoopThread.Startup(name: String(reflecting: BluetoothLinks.self))

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        thread.perform { [self] in autoreleasepool { unsafe job.runSynchronously(on: asUnownedSerialExecutor()) } }
    }
}
