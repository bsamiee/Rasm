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
    }

    enum Event: Sendable {
        case connected
        case failedToConnect
        case disconnected
        case reconnecting
    }

    private enum Phase {
        case waiting
        case connecting(CBPeripheral)
        case discovering(CBPeripheral, again: Bool)
        case reading(CBPeripheral)
        case closing(CBPeripheral)

        var device: CBPeripheral? {
            switch self {
            case .waiting: nil
            case .connecting(let device), .discovering(let device, _), .reading(let device), .closing(let device): device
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
        case .closing: true
        default: hasClients
        }
    }

    private var query: HostQuery { .bluetoothPeripheral(id) }

    func add(_ request: Request) { requests[request.id] = request }

    func remove(_ token: UUID) {
        switch requests.removeValue(forKey: token) {
        case nil: return
        case .some: services.forEach { $0.withdraw(token) }
        }
        switch (phase, central, phase.device) {
        case (.closing, _, _), (.waiting, _, _): break
        case (_, let central?, let device?) where central.state == .poweredOn && !hasClients:
            phase = .closing(device)
            switch device.state {
            case .connected: refresh(on: device)
            default: break
            }
            services.removeAll()
            device.delegate = nil
            central.cancelPeripheralConnection(device)
        case (_, _, let device?) where accepts(device): refresh(on: device)
        default: break
        }
    }

    func expire() {
        let now = ContinuousClock.now
        requests.values.forEach { request in
            switch request.startupFailure(for: query, at: now) {
            case .cancelled?: remove(request.id)
            case .some: deliver(to: request, expired: true)
            case nil: break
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
            case _ where !hasClients || central.state != .poweredOn: break
            case nil: interrupt(.absent(query))
            case let device?:
                phase = .connecting(device)
                device.delegate = self
                central.connect(device)
            }
        case .reading(let device) where accepts(device):
            refresh(on: device)
            publish(changed: false)
        default: break
        }
    }

    func received(_ event: Event, for device: CBPeripheral, error: (any Error)?) {
        expire()
        switch (phase, event, central) {
        case _ where phase.device !== device: break
        case (.connecting, .connected, _) where device.state == .connected && hasClients: discover(on: device)
        case (.closing, .connected, _), (.closing, .reconnecting, _): central?.cancelPeripheralConnection(device)
        case (_, .connected, _): break
        case _ where event != .reconnecting && device.state != .disconnected: break
        case (.closing, _, let central?):
            phase = .waiting
            start(using: central)
        case (.connecting, .failedToConnect, _), (_, .disconnected, _), (_, .reconnecting, _):
            device.delegate = nil
            phase = event == .reconnecting ? .closing(device) : .waiting
            interrupt(error.map { .foundation(query, $0 as NSError) } ?? .absent(query))
            services.removeAll()
            switch phase {
            case .closing(let pending): central?.cancelPeripheralConnection(pending)
            default: break
            }
        default: break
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

    private func refresh(on device: CBPeripheral) {
        let now = ContinuousClock.now
        let active = requests.filter { $0.value.startupFailure(for: query, at: now) == nil }
        services.forEach { $0.update(on: device, requests: active) }
    }

    // --- [DISCOVERY] -------------------------------------------------------------------

    private func discover(on device: CBPeripheral) {
        phase = .discovering(device, again: false)
        device.discoverServices([BluetoothServiceID.battery.uuid])
    }

    private func accepts(_ device: CBPeripheral) -> Bool {
        switch phase {
        case .discovering(let current, _), .reading(let current): current === device && central?.state == .poweredOn && device.state == .connected && hasClients
        default: false
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let invalidated = Set(invalidatedServices.map(ObjectIdentifier.init))
        let battery = BluetoothServiceID.battery.uuid
        switch phase {
        case _ where !accepts(peripheral): break
        case _ where !invalidated.isEmpty && !invalidatedServices.contains(where: { $0.uuid == battery }): break
        default:
            let count = services.count
            services.removeAll { invalidated.contains(ObjectIdentifier($0.service)) }
            expire()
            switch phase {
            case .discovering: phase = .discovering(peripheral, again: true)
            case .reading: discover(on: peripheral)
            default: return
            }
            publish(changed: services.count != count)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        expire()
        switch (phase, error) {
        case _ where !accepts(peripheral): break
        case (.discovering(_, true), _): discover(on: peripheral)
        case (.discovering, let error?): interrupt(.foundation(query, error as NSError))
        case (.discovering, nil):
            let battery = BluetoothServiceID.battery.uuid
            let found = peripheral.services?.filter { $0.uuid == battery } ?? []
            services.removeAll { previous in !found.contains { $0 === previous.service } }
            let first = (services.map(\.instance).max() ?? -1) + 1
            let added = found.filter { service in !services.contains { $0.service === service } }.enumerated().map { offset, service in
                BatteryService(service, instance: first + offset, peripheral: id)
            }
            services.append(contentsOf: added)
            phase = .reading(peripheral)
            let characteristics = BatteryService.characteristics
            added.forEach { peripheral.discoverCharacteristics(characteristics, for: $0.service) }
            refresh(on: peripheral)
            publish()
        default: break
        }
    }

    private func update(_ device: CBPeripheral, for attribute: CBAttribute, _ receive: (BatteryService) -> Bool) {
        expire()
        switch services.first(where: { $0.owns(attribute) }) {
        case let service? where accepts(device):
            let changed = receive(service)
            service.update(on: device, requests: requests)
            publish(changed: changed)
        default: break
        }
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

    private func publish(changed: Bool = true) {
        switch phase {
        case .reading: requests.values.filter { changed || $0.state != .observing }.forEach { deliver(to: $0) }
        case .discovering where changed: requests.values.filter { $0.state == .observing }.forEach { $0.output.yield(.success(snapshot(for: $0))) }
        default: break
        }
    }

    private func deliver(to request: Request, expired: Bool = false) {
        switch request.state {
        case .observing: break
        case _ where expired && services.isEmpty:
            request.output.yield(.failure(.timedOut(query)))
            finish(request)
            return
        case _ where !expired && !services.allSatisfy({ $0.isReady(for: request) }): return
        default: break
        }
        let result = request.output.yield(.success(snapshot(for: request)))
        switch (request.state, result) {
        case (_, .terminated): remove(request.id)
        case (.subscribing, _) where services.contains(where: \.isNotifying):
            requests[request.id]?.state = .observing
            request.timer.cancel()
        case (.observing, _) where services.contains(where: { $0.isNotifying || $0.awaitingSubscription }): break
        default: finish(request)
        }
    }

    private func finish(_ request: Request) {
        request.output.finish()
        remove(request.id)
    }

    private func interrupt(_ failure: HostError, for token: UUID? = nil, recoverable: Bool = false) {
        requests.values.filter { token == nil || token == $0.id }.forEach { request in
            switch request.state {
            case .reading where !services.isEmpty: request.output.yield(.success(snapshot(for: request, interruptedBy: failure)))
            case .subscribing where !services.isEmpty:
                request.output.yield(.success(snapshot(for: request, interruptedBy: failure)))
                request.output.yield(.failure(failure))
            default: request.output.yield(.failure(failure))
            }
            switch request.state {
            case .subscribing where recoverable: break
            default: finish(request)
            }
        }
    }
}
