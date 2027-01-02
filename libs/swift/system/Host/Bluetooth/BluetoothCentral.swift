internal import Concurrency
internal import CoreBluetooth
private import CoreFoundation
internal import Dispatch
internal import Foundation
private import MacOSSPI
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
        let batteriesOnly: Bool
        let allowDuplicates: Bool
        let reports = Broadcast<Result<BluetoothPeripheral.Advertisement, HostError>>()

        func interrupted(by state: CBManagerState) -> Self? {
            reports.yield(.failure(.bluetoothUnavailable(state)))
            switch state {
            case .unsupported:
                reports.finish()
                return nil
            default: return self
            }
        }
    }

    private struct Configuration: Equatable {
        let services: Set<BluetoothServiceID>
        let allowDuplicates: Bool

        init?(_ scans: Dictionary<UUID, Scan>.Values) {
            let filters = scans.lazy.map(\.services)
            switch filters.first {
            case nil: return nil
            case .some:
                services = filters.contains(where: \.isEmpty) ? [] : Set(filters.joined())
                allowDuplicates = scans.contains(where: \.allowDuplicates)
            }
        }

        func start(on manager: CBCentralManager) {
            manager.scanForPeripherals(withServices: services.isEmpty ? nil : services.map(\.uuid), options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates])
        }
    }

    private final class Session {
        enum State {
            case starting
            case unavailable(CBManagerState)
            case poweredOn(Configuration?)

            var report: CBManagerState? {
                switch self {
                case .starting: nil
                case .unavailable(let reason): reason
                case .poweredOn: .poweredOn
                }
            }
        }

        let manager: CBCentralManager
        var state = State.starting
        var addresses: [UUID: BluetoothDevice.Address] = [:]

        init(_ delegate: BluetoothCentral) { manager = CBCentralManager(delegate: delegate, queue: BluetoothCentral.radio.queue, options: [CBCentralManagerOptionShowPowerAlertKey: false]) }

        deinit { manager.delegate = nil }

        var current: CBManagerState? { state.report.flatMap { $0 == manager.state ? $0 : nil } }

        func scan(_ scans: Dictionary<UUID, Scan>.Values) {
            switch (state, Configuration(scans)) {
            case _ where manager.state != .poweredOn: return
            case (.poweredOn(let installed), nil) where installed != nil || manager.isScanning:
                state = .poweredOn(nil)
                manager.stopScan()
            case (.poweredOn(let installed), let plan?) where plan != installed || !manager.isScanning:
                state = .poweredOn(plan)
                plan.start(on: manager)
            case (.starting, _), (.unavailable, _), (.poweredOn, _): return
            }
        }

        func address(of peripheral: CBPeripheral) -> BluetoothDevice.Address? {
            let id = peripheral.identifier
            let address = addresses[id] ?? manager.address(for: peripheral).flatMap(BluetoothDevice.Address.init(_:))
            addresses[id] = address
            return address
        }

        func scanIsActive(on central: CBCentralManager) -> Bool {
            switch state {
            case .poweredOn(.some): central === manager && central.state == .poweredOn
            case .starting, .unavailable, .poweredOn(nil): false
            }
        }
    }

    static let radio = Radio()

    private var session: Session?
    private var scans: [UUID: Scan] = [:]
    private var inventories: [ObjectIdentifier: Deferred<[BluetoothPeripheral], HostError>] = [:]
    private var connections: [UUID: BatteryConnection] = [:]

    private var hasClients: Bool { !scans.isEmpty || !inventories.isEmpty || connections.values.contains(where: \.hasClients) }

    private func start() -> Session {
        let active = session ?? Session(self)
        session = active
        return active
    }

    private func retire(restart: Bool = false) {
        let keep = hasClients
        connections = keep ? connections.filter { $0.value.isRetained } : [:]
        session = keep ? (restart ? Session(self) : session) : nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch (session, central.state) {
        case (nil, _): return
        case (let active?, _) where central !== active.manager: return
        case (let active?, .unknown) where active.state.report == nil: return
        case (let active?, let state) where state == active.state.report: inventory()
        case (let active?, .poweredOn):
            active.state = .poweredOn(nil)
            active.scan(scans.values)
            inventory()
            connections.values.forEach { $0.start(using: central) }
        case (let active?, let state):
            let restart = active.state.report == .poweredOn
            active.state = .unavailable(state)
            scans = scans.compactMapValues { $0.interrupted(by: state) }
            exchange(&inventories, with: [:]).values.forEach { $0.resolve(with: .failure(.bluetoothUnavailable(state))) }
            connections.values.forEach { $0.unavailable(state) }
            retire(restart: restart)
        }
    }

    func register(_ scan: Scan, id: UUID) {
        scans[id] = scan
        let active = start()
        switch active.current {
        case .poweredOn: active.scan(scans.values)
        case let state?:
            scans[id] = scan.interrupted(by: state)
            retire()
        case nil: return
        }
    }

    func unregister(_ id: UUID) {
        scans.removeValue(forKey: id)?.reports.finish()
        session?.scan(scans.values)
        retire()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let describesBattery = BluetoothPeripheral.Advertisement.describesBattery(advertisementData)
        let listening = session?.scanIsActive(on: central) == true
        lazy var advertisement = BluetoothPeripheral.Advertisement(
            BluetoothPeripheral(peripheral, address: describesBattery ? session?.address(of: peripheral) : nil), data: advertisementData, rssi: rssi)
        scans.values.lazy.filter { scan in listening && (!scan.batteriesOnly || describesBattery) && (scan.services.isEmpty || scan.services.contains(where: advertisement.advertises)) }.forEach {
            scan in scan.reports.yield(.success(advertisement))
        }
    }

    func register(_ inventory: Deferred<[BluetoothPeripheral], HostError>) {
        inventories[ObjectIdentifier(inventory)] = inventory
        self.inventory()
    }

    func unregister(_ inventory: Deferred<[BluetoothPeripheral], HostError>) {
        inventories[ObjectIdentifier(inventory)] = nil
        retire()
    }

    private func inventory() {
        inventories = inventories.filter { !$0.value.isResolved }
        switch inventories.first {
        case nil: retire()
        case .some:
            let active = start()
            let result: Result<[BluetoothPeripheral], HostError>
            switch active.current {
            case nil: return
            case .poweredOn:
                active.addresses.removeAll()
                result = .success(
                    active.manager.retrieveConnectedPeripherals(withServices: [BluetoothServiceID.battery.uuid]).map { peripheral in
                        connections[peripheral.identifier]?.refreshLevels()
                        return BluetoothPeripheral(peripheral, address: active.address(of: peripheral))
                    })
            case let state?: result = .failure(.bluetoothUnavailable(state))
            }
            exchange(&inventories, with: [:]).values.forEach { $0.resolve(with: result) }
            retire()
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
            let active = start()
            switch active.current {
            case .poweredOn: connection.start(using: active.manager)
            case let state?: connection.unavailable(state, for: request.id)
            case nil: return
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

    private func receive(_ event: BatteryConnection.Event, for peripheral: CBPeripheral, from central: CBCentralManager, error: (any Error)? = nil) {
        connections[peripheral.identifier]?.received(event, for: peripheral, from: central, error: error)
        retire()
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
    public static func advertisements(
        matching services: Set<BluetoothServiceID> = [], batteriesOnly: Bool = false, allowDuplicates: Bool = false, bufferingNewest capacity: Int = 64
    ) -> some AsyncSequence<Result<Advertisement, HostError>, Never> & Sendable {
        PerIterator {
            let scan = BluetoothCentral.Scan(services: services, batteriesOnly: batteriesOnly, allowDuplicates: allowDuplicates)
            let id = UUID()
            let registration = Registration { BluetoothCentral.radio.enqueue { $0.unregister(id) } }
            let pending = Atomic<Int>(0)
            let events = scan.reports.stream(bufferingNewest: capacity) { event in event.map(\.peripheral.id) }
            do throws(HostError) {
                try HostError.checkCancellation()
                BluetoothCentral.radio.enqueue { $0.register(scan, id: id) }
            } catch { scan.reports.finish() }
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

    static func connectedPeripherals(until deadline: ContinuousClock.Instant) async throws(HostError) -> [Self] {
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

    public func reading(within limit: Duration) async throws(HostError) -> Self {
        try HostError.checkCancellation()
        let result = await batteries(.reading, until: .now + limit).first { _ in true }
        try HostError.checkCancellation()
        return try holding((result ?? .failure(.cancelled)).get())
    }

    func batteryChanges(until deadline: ContinuousClock.Instant) -> some AsyncSequence<Result<[Battery], HostError>, Never> & Sendable { PerIterator { batteries(.subscribing, until: deadline) } }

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
