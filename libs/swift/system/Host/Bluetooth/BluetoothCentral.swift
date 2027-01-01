internal import Concurrency
internal import CoreBluetooth
private import CoreFoundation
internal import Dispatch
internal import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private final class BluetoothCentral: NSObject, CBCentralManagerDelegate {
    actor Radio {
        let queue = DispatchSerialQueue(label: String(reflecting: BluetoothCentral.self))
        private let central = BluetoothCentral()

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        nonisolated func enqueue(_ operation: @escaping @Sendable (BluetoothCentral) -> Void) { queue.async { [self] in assumeIsolated { radio in operation(radio.central) } } }
    }

    struct Scan: Sendable {
        let services: Set<BluetoothServiceID>
        let reports = Broadcast<Result<BluetoothPeripheral.Advertisement, HostError>>()
    }

    static let radio = Radio()

    private var manager: CBCentralManager?
    private var reported: CBManagerState?
    private var scans: [UUID: Scan] = [:]
    private var scanning: Set<BluetoothServiceID>?
    private var inventories: [ObjectIdentifier: Deferred<[BluetoothPeripheral], HostError>] = [:]
    private var connections: [UUID: BatteryConnection] = [:]

    private func start() -> CBCentralManager? {
        switch manager {
        case nil:
            reported = nil
            manager = CBCentralManager(delegate: self, queue: Self.radio.queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            return nil
        case let manager?: return manager.state == reported ? manager : nil
        }
    }

    private func retire() {
        connections = connections.filter { _, connection in connection.isRetained }
        switch manager {
        case let manager? where scans.isEmpty && inventories.isEmpty && !connections.values.contains(where: \.hasClients):
            manager.delegate = nil
            self.manager = nil
            scanning = nil
            connections.removeAll()
        default: break
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case _ where central !== manager: break
        case _ where central.state == reported: inventory(using: central)
        case .unknown where reported == nil: break
        case .poweredOn:
            reported = .poweredOn
            scan(using: central)
            inventory(using: central)
            connections.values.forEach { $0.start(using: central) }
        case let state:
            let wasPowered = exchange(&reported, with: state) == .poweredOn
            scanning = nil
            let failure = HostError.bluetoothUnavailable(state)
            scans.values.forEach { $0.reports.yield(.failure(failure)) }
            switch state {
            case .unsupported: exchange(&scans, with: [:]).values.forEach { $0.reports.finish() }
            default: break
            }
            exchange(&inventories, with: [:]).values.forEach { $0.resolve(with: .failure(failure)) }
            connections.values.forEach { $0.unavailable(state) }
            retire()
            switch manager {
            case let current? where wasPowered:
                current.delegate = nil
                manager = nil
                _ = start()
            default: break
            }
        }
    }

    func register(_ scan: Scan, id: UUID) {
        scans[id] = scan
        switch start() {
        case let central? where central.state == .poweredOn: self.scan(using: central)
        case let central?:
            scan.reports.yield(.failure(.bluetoothUnavailable(central.state)))
            switch central.state {
            case .unsupported: unregister(id)
            default: break
            }
        case nil: break
        }
    }

    func unregister(_ id: UUID) {
        scans.removeValue(forKey: id)?.reports.finish()
        switch manager {
        case let manager? where ready(manager): scan(using: manager)
        default: break
        }
        retire()
    }

    private func scan(using central: CBCentralManager) {
        let filters = scans.values.lazy.map(\.services)
        let services: Set<BluetoothServiceID>? = filters.isEmpty ? nil : filters.contains(where: \.isEmpty) ? [] : Set(filters.joined())
        switch services {
        case _ where services == scanning && central.isScanning == (services != nil): break
        case nil: central.stopScan()
        case let selected?: central.scanForPeripherals(withServices: selected.isEmpty ? nil : selected.map(\.uuid), options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
        scanning = services
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        switch scanning {
        case .some where ready(central):
            let advertisement = BluetoothPeripheral.Advertisement(peripheral, data: advertisementData, rssi: rssi)
            scans.values.lazy.filter { $0.services.isEmpty || $0.services.contains(where: advertisement.advertises) }.forEach { $0.reports.yield(.success(advertisement)) }
        default: break
        }
    }

    func register(_ inventory: Deferred<[BluetoothPeripheral], HostError>) {
        switch inventory.result {
        case nil:
            inventories[ObjectIdentifier(inventory)] = inventory
            switch start() {
            case let central?: self.inventory(using: central)
            case nil: break
            }
        case .some: break
        }
    }

    func unregister(_ inventory: Deferred<[BluetoothPeripheral], HostError>) {
        inventories[ObjectIdentifier(inventory)] = nil
        retire()
    }

    private func inventory(using central: CBCentralManager) {
        let waiting = exchange(&inventories, with: [:]).values.filter { !$0.isResolved }
        switch waiting.first {
        case .some:
            let result: Result<[BluetoothPeripheral], HostError> =
                central.state == .poweredOn
                ? .success(central.retrieveConnectedPeripherals(withServices: [BluetoothServiceID.battery.uuid]).map(BluetoothPeripheral.init)) : .failure(.bluetoothUnavailable(central.state))
            waiting.forEach { $0.resolve(with: result) }
            retire()
        case nil: break
        }
    }

    func register(_ request: BatteryConnection.Request, for id: UUID) {
        switch request.startupFailure(for: .bluetoothPeripheral(id)) {
        case let failure?:
            request.output.yield(.failure(failure))
            request.output.finish()
        case nil:
            let connection = connections[id] ?? BatteryConnection(id: id)
            connection.add(request)
            connections[id] = connection
            switch start() {
            case let central? where central.state == .poweredOn: connection.start(using: central)
            case let central?: connection.unavailable(central.state, for: request.id)
            case nil: break
            }
        }
    }

    func expire(_ id: UUID) {
        connections[id]?.expire()
        retire()
    }

    func unregister(_ request: UUID, for id: UUID) {
        connections[id]?.remove(request)
        retire()
    }

    private func ready(_ central: CBCentralManager) -> Bool { central === manager && reported == .poweredOn && central.state == .poweredOn }

    private func receive(_ event: BatteryConnection.Event, for peripheral: CBPeripheral, from central: CBCentralManager, error: (any Error)? = nil) {
        switch connections[peripheral.identifier] {
        case let connection? where ready(central):
            connection.received(event, for: peripheral, error: error)
            retire()
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) { receive(.connected, for: peripheral, from: central) }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) { receive(.failedToConnect, for: peripheral, from: central, error: error) }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) { receive(.disconnected, for: peripheral, from: central, error: error) }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, timestamp _: CFAbsoluteTime, isReconnecting: Bool, error: (any Error)?) {
        receive(isReconnecting ? .reconnecting : .disconnected, for: peripheral, from: central, error: error)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BluetoothPeripheral {
    public static func advertisements(matching services: Set<BluetoothServiceID> = [], bufferingNewest capacity: Int = 64) -> some AsyncSequence<Result<Advertisement, HostError>, Never> & Sendable {
        PerIterator {
            let scan = BluetoothCentral.Scan(services: services)
            let id = UUID()
            let registration = Registration { BluetoothCentral.radio.enqueue { $0.unregister(id) } }
            let pending = Atomic<Int>(0)
            let events = scan.reports.stream(bufferingNewest: capacity) { event in event.map(\.peripheral.id) }
            Task.isCancelled ? scan.reports.finish() : BluetoothCentral.radio.enqueue { $0.register(scan, id: id) }
            return events.map { delivery -> Result<Advertisement, HostError> in
                defer { extendLifetime(registration) }
                let missed = Int(clamping: UInt(pending.exchange(0, ordering: .relaxed)) + UInt(delivery.missed))
                switch delivery.element {
                case .success(var sample):
                    sample.missed = missed
                    return .success(sample)
                case .failure(let failure):
                    pending.store(missed, ordering: .relaxed)
                    return .failure(failure)
                }
            }.singleReader()
        }
    }

    public static func connectedBatteries(until deadline: ContinuousClock.Instant) async throws(HostError) -> [Self] {
        try HostError.checkCancellation()
        let inventory = Deferred<[Self], HostError>()
        defer {
            inventory.resolve(with: .failure(.cancelled))
            BluetoothCentral.radio.enqueue { $0.unregister(inventory) }
        }
        let result = try await Task.withDeadline(at: deadline, clock: .continuous, or: HostError.timedOut(.bluetooth)) { () async throws(HostError) -> [Self] in
            BluetoothCentral.radio.enqueue { $0.register(inventory) }
            return try await inventory.value()
        }
        try HostError.checkCancellation()
        return result
    }

    public func batteries(until deadline: ContinuousClock.Instant) async throws(HostError) -> [Battery] {
        try HostError.checkCancellation()
        let result = await batteries(.reading, until: deadline).first { _ in true }
        try HostError.checkCancellation()
        return try (result ?? .failure(.cancelled)).get()
    }

    public func batteryChanges(until deadline: ContinuousClock.Instant) -> some AsyncSequence<Result<[Battery], HostError>, Never> & Sendable {
        PerIterator { batteries(.subscribing, until: deadline) }
    }

    private func batteries(_ state: BatteryConnection.Request.State, until deadline: ContinuousClock.Instant) -> AsyncStream<Result<[Battery], HostError>> {
        Task.isCancelled
            ? AsyncStream { $0.finish() }
            : AsyncStream(bufferingPolicy: .bufferingNewest(2)) { [id] output in
                let token = UUID()
                let timer = Task<Void, Never> {
                    do {
                        try await Task.sleep(until: deadline, clock: .continuous)
                        BluetoothCentral.radio.enqueue { $0.expire(id) }
                    } catch is CancellationError { return } catch {
                        output.yield(.failure(.foundation(.bluetoothPeripheral(id), error as NSError)))
                        output.finish()
                    }
                }
                output.onTermination = { _ in
                    timer.cancel()
                    BluetoothCentral.radio.enqueue { $0.unregister(token, for: id) }
                }
                let request = BatteryConnection.Request(id: token, deadline: deadline, timer: timer, output: output, state: state)
                BluetoothCentral.radio.enqueue { $0.register(request, for: id) }
            }
    }
}
