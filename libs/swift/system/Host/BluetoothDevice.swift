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
        let changes = Broadcast<Void>()

        @objc func linkChanged(_: IOBluetoothUserNotification, device _: IOBluetoothDevice) { changes.yield(()) }
    }

    final class Subscription {
        private let end: () -> Void

        init(end: @escaping () -> Void) { self.end = end }

        deinit { end() }
    }

    struct Calls: Sendable {
        var paired: @Sendable () -> [String] = {
            (IOBluetoothDevice.pairedDevices() ?? []).compactMap { member in member as? IOBluetoothDevice }.filter { device in device.isPaired() }.compactMap(\.addressString)
        }

        var read: @Sendable (String) -> BluetoothDevice = { id in
            let device = IOBluetoothDevice(addressString: id)
            return BluetoothDevice(id: id, name: device?.name, isConnected: device?.isConnected() == true)
        }

        var connections: @Sendable (Observer) -> Subscription? = { observer in
            IOBluetoothDevice.register(forConnectNotifications: observer, selector: #selector(Observer.linkChanged(_:device:))).map { token -> Subscription in
                let power = [Notification.Name.IOBluetoothHostControllerPoweredOff, .IOBluetoothHostControllerPoweredOn].map { name in
                    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in observer.changes.yield(()) }
                }
                return Subscription {
                    token.unregister()
                    power.forEach { token in NotificationCenter.default.removeObserver(token) }
                }
            }
        }

        var disconnection: @Sendable (String, Observer) -> Subscription? = { id, observer in
            let token: IOBluetoothUserNotification? = IOBluetoothDevice(addressString: id)?.register(forDisconnectNotification: observer, selector: #selector(Observer.linkChanged(_:device:)))
            return token.map { token in Subscription { token.unregister() } }
        }

        var link: @Sendable (String, Bool, BluetoothHCIPageTimeout) -> IOReturn = { id, connected, timeout in
            let device = IOBluetoothDevice(addressString: id)
            return (connected ? device?.openConnection(nil, withPageTimeout: timeout, authenticationRequired: false) : device?.closeConnection()) ?? kIOReturnNoDevice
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
    private var disconnections: [Subscription] = []
    private var busy: [String: BluetoothDevice] = [:]

    init(_ calls: Calls, observer: Observer = Observer()) { (self.calls, self.observer) = (calls, observer) }

    isolated deinit { (connections, disconnections) = (nil, []) }

    static var shared: BluetoothLinks {
        held.withLock { held in
            let links = held.links ?? BluetoothLinks(Calls(), observer: observer)
            held = Held(links: links)
            return links
        }
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe executor.asUnownedSerialExecutor() }

    // --- [READINGS]

    func inventory(observing: Bool = false) throws(HostError) -> [BluetoothDevice] {
        let addresses = calls.paired()
        disconnections = try observing ? watching(addresses) : disconnections
        return addresses.sorted().map { id in busy[id] ?? calls.read(id) }
    }

    nonisolated func linkChanges() -> some AsyncSequence<Result<[BluetoothDevice], HostError>, Never> & Sendable {
        observer.changes.stream(bufferingPolicy: .bufferingNewest(1)).readings { [self] in await Result { () async throws(HostError) in try await inventory(observing: true) } }
    }

    private func reading(of id: String, observing: Bool = false) throws(HostError) -> BluetoothDevice {
        try HostQuery.bluetoothDevice(id).require(inventory(observing: observing).first { device in device.id == id })
    }

    private func watching(_ addresses: [String]) throws(HostError) -> [Subscription] {
        connections = if let connections { connections } else { try HostQuery.bluetooth.require(calls.connections(observer)) }
        return try addresses.filter { id in busy[id] == nil && calls.read(id).isConnected }.map { id throws(HostError) -> Subscription? in
            let subscription = calls.disconnection(id, observer)
            try HostError.require(subscription != nil || !calls.read(id).isConnected, .absent(.bluetoothDevice(id)))
            return subscription
        }.compactMap(\.self)
    }

    // --- [REQUESTS]

    nonisolated func setConnected<C: Clock<Duration>>(_ connected: Bool, _ id: String, until deadline: C.Instant, clock: C) async throws(HostError) -> BluetoothDevice {
        let query = HostQuery.bluetoothDevice(id)
        let submitted = Mutex<IOReturn?>(nil)
        do throws(HostError) {
            let settled = try await Task.withDeadline(at: deadline, clock: clock) { [self] () async throws(HostError) in
                try await locks.withLock(for: id) { () async throws(HostError) in
                    let current = try await reading(of: id)
                    return try await current.isConnected == connected
                        ? current
                        : confirming(connected, id) { [self] () throws(HostError) in
                            try HostError.checkCancellation()
                            let remaining = clock.now.duration(to: deadline)
                            try HostError.require(remaining > .zero, .timedOut(query))
                            let status = calls.link(id, connected, Self.pageTimeout(for: remaining))
                            submitted.withLock { submitted in submitted = status }
                            try query.check(status)
                        }
                }
            }
            try HostError.checkCancellation()
            return try HostError.require(settled, or: .timedOut(query))
        } catch {
            let status = try MachStatus(HostError.require(submitted.withLock(\.self), or: error))
            let readBack = await withTaskCancellationShield { await Result { () async throws(HostError) in try await reading(of: id) } }
            throw HostError.bluetoothLink(address: id, requested: connected, status: status, readBack: readBack).adding([error == .mach(query, status) ? nil : error])
        }
    }

    static func pageTimeout(for remaining: Duration) -> BluetoothHCIPageTimeout {
        let slot = Duration.microseconds(625)
        let budget = min(remaining, slot * Int(BluetoothHCIPageTimeout.max))
        let whole = Int(budget / slot)
        return BluetoothHCIPageTimeout(whole + (slot * whole < budget ? 1 : 0))
    }

    private func reserve(_ id: String) throws(HostError) -> BluetoothDevice {
        let device = try reading(of: id)
        busy[id] = device
        return device
    }

    private func release(_ id: String) {
        busy[id] = nil
        observer.changes.yield(())
    }

    private nonisolated func confirming(_ connected: Bool, _ id: String, _ submit: @escaping @Sendable () throws(HostError) -> Void) async throws(HostError) -> BluetoothDevice {
        let wakes = observer.changes.stream(bufferingPolicy: .bufferingNewest(1))
        let reserved = try await reserve(id)
        let refusal = reserved.isConnected == connected ? nil : await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) { HostError.failure(of: submit) }
        await release(id)
        try refusal?.raise()
        let readings = wakes.readings { [self] in await Result { () async throws(HostError) in try await reading(of: id, observing: true) } }
        return try await HostError.require(readings.first { reading in reading.map { device in device.isConnected == connected } != .success(false) }, or: .cancelled).get()
    }
}

private final class RunLoopExecutor: SerialExecutor {
    private let thread = DedicatedRunLoopThread(name: String(reflecting: BluetoothLinks.self))

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        thread.perform { [self] in autoreleasepool { unsafe job.runSynchronously(on: asUnownedSerialExecutor()) } }
    }
}
