internal import CoreBluetooth
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

final class BatteryConnection: NSObject, CBPeripheralDelegate {
    struct Request: Sendable {
        enum State: Sendable {
            case reading
            case subscribing
            case observing
        }

        let id: UUID
        let deadline: ContinuousClock.Instant
        let timer: Task<Void, Never>
        let output: AsyncStream<Result<[BluetoothPeripheral.Battery], HostError>>.Continuation
        var state: State

        var wantsNotifications: Bool { state != .reading }

        func startupFailure(for query: HostQuery, at now: ContinuousClock.Instant = .now) -> HostError? {
            switch state {
            case .observing: nil
            case .reading, .subscribing: timer.isCancelled ? .cancelled : now >= deadline ? .timedOut(query) : nil
            }
        }

        enum Delivery {
            case sample(HostError? = nil)
            case failure(HostError)
            case observe, finish
        }

        func delivery(in services: [BatteryService], expired: Bool, query: HostQuery) -> ArraySlice<Delivery> {
            switch state {
            case .observing where services.contains(where: { $0.isNotifying || $0.awaitingSubscription }): [.sample()]
            case .observing: [.sample(), .finish]
            case _ where expired && services.isEmpty: [.failure(.timedOut(query)), .finish]
            case _ where !expired && !services.allSatisfy({ $0.isReady(for: self) }): []
            case .subscribing where services.contains(where: \.isNotifying): [.sample(), .observe]
            case .reading, .subscribing: [.sample(), .finish]
            }
        }

        func interruption(_ failure: HostError, query: HostQuery, hasServices: Bool, recoverable: Bool, disconnected: Bool) -> ArraySlice<Delivery> {
            switch state {
            case .reading where hasServices: return [.sample(failure), .finish]
            case .subscribing where hasServices && recoverable: return [.sample(failure), .failure(failure)]
            case .subscribing where hasServices: return [.sample(failure), .failure(failure), .finish]
            case .subscribing where recoverable: return [.failure(failure)]
            case .observing where disconnected: return [.failure(failure), .failure(.absent(query)), .finish]
            case .reading, .subscribing, .observing: return [.failure(failure), .finish]
            }
        }
    }

    enum Event: Sendable {
        case connected
        case failedToConnect
        case disconnected
        case reconnecting
    }

    private enum Phase {
        enum Stage {
            case connecting
            case discovering(again: Bool)
            case reading, closing
        }

        case waiting
        case active(CBPeripheral, Stage)

        var device: CBPeripheral? {
            switch self {
            case .waiting: nil
            case .active(let device, _): device
            }
        }

        func accepts(_ device: CBPeripheral, central: CBCentralManager?, hasClients: Bool) -> Bool {
            switch self {
            case .active(let current, .discovering), .active(let current, .reading): current === device && central?.state == .poweredOn && device.state == .connected && hasClients
            case .waiting, .active(_, .connecting), .active(_, .closing): false
            }
        }

        func refreshing(central: CBCentralManager?, hasClients: Bool, polling: Bool) -> [(BatteryConnection) -> Void] {
            switch self {
            case .active(let device, .reading) where accepts(device, central: central, hasClients: hasClients):
                let read: (BatteryConnection) -> Void = { $0.refresh(on: device, polling: polling) }
                return polling ? [read] : [read, { $0.publish(changed: false) }]
            case .waiting, .active: return []
            }
        }

        mutating func withdraw(central: CBCentralManager?, hasClients: Bool) -> [(BatteryConnection) -> Void] {
            switch self {
            case .waiting, .active(_, .closing): return []
            case .active(let device, _) where !hasClients && central?.state == .poweredOn:
                self = .active(device, .closing)
                let close: (BatteryConnection) -> Void = { connection in
                    connection.services.removeAll()
                    device.delegate = nil
                    connection.central?.cancelPeripheralConnection(device)
                }
                return device.state == .connected ? [{ $0.refresh(on: device) }, close] : [close]
            case .active(let device, _) where accepts(device, central: central, hasClients: hasClients): return [{ $0.refresh(on: device) }]
            case .active: return []
            }
        }
    }

    private let id: UUID
    private weak var central: CBCentralManager?
    private var requests: [UUID: Request] = [:]
    private var phase = Phase.waiting
    private var services: [BatteryService] = []

    init(id: UUID) { self.id = id }

    var hasClients: Bool { !requests.isEmpty }

    var isRetained: Bool {
        switch phase {
        case .active(_, .closing): true
        case .waiting, .active: hasClients
        }
    }

    private var query: HostQuery { .bluetoothPeripheral(id) }

    func add(_ request: Request) { requests[request.id] = request }

    func remove(_ token: UUID) {
        switch requests.removeValue(forKey: token) {
        case nil: return
        case .some:
            services.forEach { $0.withdraw(token) }
            phase.withdraw(central: central, hasClients: hasClients).forEach { $0(self) }
        }
    }

    func expire() {
        let now = ContinuousClock.now
        requests.values.compactMap { request in request.startupFailure(for: query, at: now).map { (request, $0) } }.forEach { request, failure in
            switch failure {
            case .cancelled: remove(request.id)
            default: deliver(request, expired: true)
            }
        }
    }

    // --- [CONNECTION] ------------------------------------------------------------------

    func start(using central: CBCentralManager) {
        self.central = central
        expire()
        switch phase {
        case .waiting where hasClients && central.state == .poweredOn:
            let device =
                central.retrievePeripherals(withIdentifiers: [id]).first { $0.identifier == id }
                ?? central.retrieveConnectedPeripherals(withServices: [BluetoothServiceID.battery.uuid]).first { $0.identifier == id }
            expire()
            switch device {
            case _ where !hasClients || central.state != .poweredOn: return
            case nil: interrupt(.absent(query))
            case let device?:
                phase = .active(device, .connecting)
                device.delegate = self
                central.connect(device)
            }
        case .waiting, .active: phase.refreshing(central: central, hasClients: hasClients, polling: false).forEach { $0(self) }
        }
    }

    func received(_ event: Event, for device: CBPeripheral, from manager: CBCentralManager, error: (any Error)?) {
        switch (manager.state, phase.device) {
        case (.poweredOn, let current?) where manager === central && current === device: expire()
        default: return
        }
        func disconnected(_ next: Phase) {
            phase = next
            device.delegate = nil
            interrupt(error.map { .foundation(query, $0 as NSError) } ?? .absent(query), disconnected: error != nil)
            services.removeAll()
        }
        switch (phase, event) {
        case (.active(_, .connecting), .connected) where device.state == .connected && hasClients: discover(on: device)
        case (.active(_, .closing), .connected), (.active(_, .closing), .reconnecting): manager.cancelPeripheralConnection(device)
        case (_, .connected): return
        case _ where event != .reconnecting && device.state != .disconnected: return
        case (.active(_, .closing), _):
            phase = .waiting
            start(using: manager)
        case (_, .reconnecting):
            disconnected(.active(device, .closing))
            manager.cancelPeripheralConnection(device)
        case (.active(_, .connecting), .failedToConnect), (_, .disconnected): disconnected(.waiting)
        case (_, .failedToConnect): return
        }
    }

    func unavailable(_ state: CBManagerState, for token: UUID? = nil) {
        expire()
        phase.device?.delegate = nil
        phase = .waiting
        central = nil
        interrupt(.bluetoothUnavailable(state), for: token, recoverable: state != .unsupported)
        services.removeAll()
    }

    func refreshLevels() { phase.refreshing(central: central, hasClients: hasClients, polling: true).forEach { $0(self) } }

    private func refresh(on device: CBPeripheral, polling: Bool = false) {
        let now = ContinuousClock.now
        let active = requests.filter { $0.value.startupFailure(for: query, at: now) == nil }
        services.forEach { $0.update(on: device, requests: active, polling: polling) }
    }

    // --- [DISCOVERY] -------------------------------------------------------------------

    private func accepts(_ device: CBPeripheral) -> Bool { phase.accepts(device, central: central, hasClients: hasClients) }

    private func discover(on device: CBPeripheral) {
        phase = .active(device, .discovering(again: false))
        device.discoverServices([BluetoothServiceID.battery.uuid])
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let invalidated = Set(invalidatedServices.map(ObjectIdentifier.init))
        let battery = BluetoothServiceID.battery.uuid
        let relevant = invalidated.isEmpty || invalidatedServices.contains { $0.uuid == battery }
        switch phase {
        case .active where accepts(peripheral) && relevant:
            let count = services.count
            services.removeAll { invalidated.contains(ObjectIdentifier($0.service)) }
            expire()
            switch phase {
            case .active(_, .discovering): phase = .active(peripheral, .discovering(again: true))
            case .active(_, .reading): discover(on: peripheral)
            case .waiting, .active(_, .closing), .active(_, .connecting): return
            }
            publish(changed: services.count != count)
        case .waiting, .active: return
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        expire()
        switch (phase, error) {
        case _ where !accepts(peripheral): return
        case (.active(_, .discovering(true)), _): discover(on: peripheral)
        case (.active(_, .discovering), let error?): interrupt(.foundation(query, error as NSError))
        case (.active(_, .discovering), nil):
            let battery = BluetoothServiceID.battery.uuid
            let found = peripheral.services?.filter { $0.uuid == battery } ?? []
            services.removeAll { previous in !found.contains { $0 === previous.service } }
            let first = (services.map(\.instance).max() ?? -1) + 1
            let added = found.filter { service in !services.contains { $0.service === service } }.enumerated().map { offset, service in
                BatteryService(service, instance: first + offset, peripheral: id)
            }
            services.append(contentsOf: added)
            phase = .active(peripheral, .reading)
            let characteristics = BatteryService.characteristics
            added.forEach { peripheral.discoverCharacteristics(characteristics, for: $0.service) }
            refresh(on: peripheral)
            publish()
        case (.waiting, _), (.active, _): return
        }
    }

    private func update(_ device: CBPeripheral, for attribute: CBAttribute, _ receive: (BatteryService) -> Bool) {
        expire()
        let service = services.first { $0.owns(attribute) && accepts(device) }
        let changed = service.map(receive)
        service?.update(on: device, requests: requests)
        publish(changed: changed)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) { update(peripheral, for: service) { $0.discover(error: error) } }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: (any Error)?) {
        update(peripheral, for: characteristic) { $0.discoverFormat(on: peripheral, error: error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: (any Error)?) { update(peripheral, for: descriptor) { $0.received(descriptor, error: error) } }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        update(peripheral, for: characteristic) { $0.notificationChanged(characteristic, error: error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        update(peripheral, for: characteristic) { $0.received(characteristic, error: error, requests: requests) }
    }

    // --- [DELIVERY] --------------------------------------------------------------------

    private func snapshot(for request: Request, interruptedBy failure: HostError? = nil) -> [BluetoothPeripheral.Battery] {
        let presentations = services.allSatisfy(\.hasPresentation) ? services.compactMap(\.presentationID) : []
        let identities = [BluetoothPeripheral.Battery.ID: Int](presentations.lazy.map { ($0, 1) }, uniquingKeysWith: +)
        return services.map { $0.battery(for: request, identities: identities, interruptedBy: failure) }
    }

    private func publish(changed: Bool? = true) {
        switch (phase, changed) {
        case (.active(_, .reading), let changed?): requests.values.filter { changed || $0.state != .observing }.forEach { deliver($0) }
        case (.active(_, .discovering), true): requests.values.filter { $0.state == .observing }.forEach { $0.output.yield(.success(snapshot(for: $0))) }
        case (.waiting, _), (.active, _): return
        }
    }

    private func deliver(_ request: Request, expired: Bool = false) { send(request.delivery(in: services, expired: expired, query: query), to: request) }

    private func send(_ events: ArraySlice<Request.Delivery>, to request: Request) {
        let report: Result<[BluetoothPeripheral.Battery], HostError>
        switch events.first {
        case nil: return
        case .observe?:
            requests[request.id]?.state = .observing
            request.timer.cancel()
            return
        case .finish?:
            request.output.finish()
            remove(request.id)
            return
        case .sample(let failure)?: report = .success(snapshot(for: request, interruptedBy: failure))
        case .failure(let failure)?: report = .failure(failure)
        }
        switch request.output.yield(report) {
        case .terminated: remove(request.id)
        default: send(events.dropFirst(), to: request)
        }
    }

    private func interrupt(_ failure: HostError, for token: UUID? = nil, recoverable: Bool = false, disconnected: Bool = false) {
        requests.values.filter { token == nil || token == $0.id }.forEach { request in
            send(request.interruption(failure, query: query, hasServices: !services.isEmpty, recoverable: recoverable, disconnected: disconnected), to: request)
        }
    }
}
