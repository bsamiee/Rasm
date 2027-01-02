internal import CDarwin.IOBluetooth
internal import Concurrency
private import CoreAudio
private import CoreBluetooth
internal import Dispatch
internal import Encoding
internal import Foundation
internal import IOBluetooth
internal import MacOSSPI
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class BluetoothLinks: Sendable {
    final class Observer: NSObject, Sendable {
        private struct Coverage: Sendable {
            var registrations: [ObjectIdentifier: (address: String?, identity: ObjectIdentifier?)] = [:]
            var invalidated: Set<String>? = []
            var requests: [String: (changes: Broadcast<Void>, prepared: Bool)] = [:]

            mutating func invalidate(_ address: String?, retiring: Bool) -> [Broadcast<Void>] {
                switch address {
                case let address?:
                    requests[address]?.prepared = false
                    invalidated = retiring ? invalidated?.union([address]) : invalidated
                    return requests[address].map { [$0.changes] } ?? []
                case nil:
                    requests = requests.mapValues { ($0.changes, false) }
                    invalidated = nil
                    return requests.values.map(\.changes)
                }
            }
        }

        let changes = Broadcast<Void>()
        private let coverage = Mutex(Coverage())

        func observe(_ token: IOBluetoothUserNotification, address: String? = nil, device: IOBluetoothDevice? = nil, cleanup: @escaping () -> Void = {}) -> Subscription {
            let id = ObjectIdentifier(token)
            let identity = device.map(ObjectIdentifier.init)
            coverage.withLock { $0.registrations[id] = (address, identity) }
            return Subscription(identity: identity) { [self] in
                coverage.withLock { $0.registrations[id] = nil }
                token.unregister()
                cleanup()
                extendLifetime(device)
            }
        }

        @objc func linkChanged(_ token: IOBluetoothUserNotification, device: IOBluetoothDevice) {
            let id = ObjectIdentifier(token)
            let identity = ObjectIdentifier(device)
            let signals = coverage.withLock { held -> [Broadcast<Void>] in
                switch held.registrations[id] {
                case let registration? where registration.identity == nil || registration.identity == identity:
                    return held.invalidate(registration.address ?? device.addressString, retiring: registration.address != nil) + [changes]
                case .some, nil: return []
                }
            }
            signals.forEach { $0.yield(()) }
        }

        func invalidate(_ address: String? = nil, from token: ObjectIdentifier? = nil) {
            let signals = coverage.withLock { held -> [Broadcast<Void>] in
                let registration = token.flatMap { held.registrations[$0] }
                return token == nil || registration != nil ? held.invalidate(address, retiring: token == nil || registration?.address != nil) + [changes] : []
            }
            signals.forEach { $0.yield(()) }
        }

        func takeInvalidations() -> Set<String>? { coverage.withLock { exchange(&$0.invalidated, with: []) } }
        func prepare(_ address: String, wakes: Broadcast<Void>) { coverage.withLock { $0.requests[address] = (wakes, true) } }
        func withdraw(_ address: String) { coverage.withLock { $0.requests[address] = nil } }

        func admit(_ address: String, remaining: Duration) throws(HostError) -> Bool {
            try coverage.withLock { held throws(HostError) in
                try HostError.checkCancellation()
                try HostError.require(remaining > .zero, .timedOut(.bluetoothDevice(address)))
                defer { held.requests[address]?.prepared = false }
                return held.requests[address]?.prepared == true
            }
        }
    }

    final class Subscription {
        let identity: ObjectIdentifier?
        private let end: () -> Void

        init(identity: ObjectIdentifier? = nil, end: @escaping () -> Void) { (self.identity, self.end) = (identity, end) }

        deinit { end() }
    }

    struct Calls: Sendable {
        var paired: @Sendable ([ObjectIdentifier: String]) throws(HostError) -> [(id: String, device: AnyObject)] = { reserved throws(HostError) in
            let rows = try Calls.devices().map { device throws(HostError) -> (id: String, device: AnyObject) in
                switch reserved[ObjectIdentifier(device)] {
                case let id?: (id, device)
                case nil: (try HostQuery.bluetooth.require(device.addressString), device)
                }
            }
            let addresses = rows.compactMap { BluetoothDevice.Address($0.id) }
            try HostError.require(Set(addresses).count == rows.count, .unsupported(.bluetooth))
            return rows
        }

        var read: @Sendable (String) throws(HostError) -> BluetoothDevice = { id throws(HostError) in
            let query = HostQuery.bluetoothDevice(id)
            let device = try query.require(IOBluetoothDevice(addressString: id))
            try HostError.require(device.addressString == id && device.isPaired(), .absent(query))
            return BluetoothDevice(device, id: id)
        }

        var connections: @Sendable (Observer) -> Subscription? = { observer in
            let connection = CBManager.authorization == .allowedAlways ? IOBluetoothDevice.register(forConnectNotifications: observer, selector: #selector(Observer.linkChanged(_:device:))) : nil
            return connection.map { token -> Subscription in
                let id = ObjectIdentifier(token)
                let names: [Notification.Name] = [
                    .IOBluetoothHostControllerPoweredOff, .IOBluetoothHostControllerPoweredOn, Notification.Name(kIOBluetoothDeviceNameChangedNotification),
                    Notification.Name(kIOBluetoothDeviceServicesChangedNotification), Notification.Name(kIOBluetoothDeviceInquiryInfoChangedNotification)
                ]
                let registrations = names.map { name in
                    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in observer.invalidate((note.object as? IOBluetoothDevice)?.addressString, from: id) }
                }
                return observer.observe(token) { registrations.forEach { token in NotificationCenter.default.removeObserver(token) } }
            }
        }

        var disconnection: @Sendable (String, Observer) -> Subscription? = { id, observer in
            let device = IOBluetoothDevice(addressString: id)
            let token: IOBluetoothUserNotification? = device?.register(forDisconnectNotification: observer, selector: #selector(Observer.linkChanged(_:device:)))
            return token.map { token in observer.observe(token, address: id, device: device) }
        }

        var link: @Sendable (String, ObjectIdentifier, Bool, () throws(HostError) -> BluetoothHCIPageTimeout?) throws(HostError) -> IOReturn? = { id, identity, connected, admit throws(HostError) in
            let device = try Calls.pinned(id, identity)
            return try device.isConnected() == connected
                ? nil : admit().map { timeout in connected ? device.openConnection(nil, withPageTimeout: timeout, authenticationRequired: false) : device.closeConnection() }
        }

        var remove: @Sendable (String, ObjectIdentifier, () throws(HostError) -> Bool) throws(HostError) -> BluetoothPairingRemoval? = { id, identity, admit throws(HostError) in
            let device = try Calls.pinned(id, identity)
            try Calls.controllerFailure?.raise()
            return try admit() ? device.removePairing() : nil
        }

        var isPaired: @Sendable (AnyObject) throws(HostError) -> Bool = { selected throws(HostError) in
            let device = try HostQuery.bluetooth.require(selected as? IOBluetoothDevice)
            let paired = device.isPaired()
            try Calls.controllerFailure?.raise()
            return paired
        }

        var audioDeviceID: @Sendable (AnyObject, AudioDevice.Route) -> UInt32? = { selected, route in
            (selected as? IOBluetoothDevice).flatMap { device in
                let endpoint = device.isPaired() && device.isConnected() ? (route == .input ? device.inputAudioDeviceID : device.outputAudioDeviceID) : nil
                return endpoint.flatMap { number in
                    let id = number.uint32Value
                    return id != kAudioObjectUnknown && IOBluetoothDevice.forAudioDeviceID(id) === device ? id : nil
                }
            }
        }

        var audioDevices: @Sendable () throws(HostError) -> [AudioDevice] = { () throws(HostError) in try AudioDevice.all }

        private static func devices() throws(HostError) -> [IOBluetoothDevice] {
            try HostError.require(CBManager.authorization == .allowedAlways, .bluetoothUnavailable(.unauthorized))
            let devices: [IOBluetoothDevice] = try HostQuery.bluetooth.decode(IOBluetoothDevice.pairedDevices() ?? [])
            let failure = devices.isEmpty ? controllerFailure : nil
            try failure?.raise()
            try HostError.require(CBManager.authorization == .allowedAlways, .bluetoothUnavailable(.unauthorized))
            return devices
        }

        private static var controllerFailure: HostError? {
            switch CBManager.authorization {
            case .allowedAlways:
                switch IOBluetoothHostController.default()?.powerState {
                case kBluetoothHCIPowerStateON?: nil
                case kBluetoothHCIPowerStateOFF?: .bluetoothUnavailable(.poweredOff)
                default: .bluetoothUnavailable(.unknown)
                }
            default: .bluetoothUnavailable(.unauthorized)
            }
        }

        private static func pinned(_ id: String, _ identity: ObjectIdentifier) throws(HostError) -> IOBluetoothDevice {
            let query = HostQuery.bluetoothDevice(id)
            let matches = try devices().filter { ObjectIdentifier($0) == identity }
            let device = try query.require(matches.count == 1 ? matches.first : nil)
            try HostError.require(device.isPaired() && device.addressString == id, .absent(query))
            return device
        }
    }

    private struct Held: Sendable { weak let links: BluetoothLinks? }

    private static let observer = Observer()
    private static let held = Mutex(Held(links: nil))

    private let observer: Observer
    private let calls: Calls
    private let locks = AsyncLock(keyedBy: String.self)
    private let busy = Mutex<[ObjectIdentifier: (snapshot: BluetoothDevice, released: Deferred<Void, Never>)]>([:])
    private let registration = Mutex<Task<Subscriptions, Never>?>(nil)

    init(_ calls: Calls, observer: Observer = Observer()) { (self.calls, self.observer) = (calls, observer) }

    private var subscriptions: Subscriptions {
        get async {
            let startup = registration.withLock { pending in
                let task = pending ?? Task { [calls, observer] in await Subscriptions(calls, observer: observer) }
                pending = task
                return task
            }
            return await startup.value
        }
    }

    static var shared: BluetoothLinks {
        held.withLock { held in
            let links = held.links ?? BluetoothLinks(Calls(), observer: observer)
            held = Held(links: links)
            return links
        }
    }

    // --- [READINGS] ---------------------------------------------------------------------

    private struct Sample: Sendable {
        let value: BluetoothDevice
        let identity: ObjectIdentifier
        let reserved: Bool
    }

    private enum Observation: Equatable, Sendable {
        case inventory
        case link(Bool)
        case removal
    }

    private func devices(reading identity: ObjectIdentifier? = nil) throws(HostError) -> [String: AnyObject] {
        let reserved = busy.withLock { $0.filter { key, _ in key != identity }.mapValues(\.snapshot.id) }
        let rows = try calls.paired(reserved)
        let devices = Dictionary(rows.map { ($0.id, $0.device) }) { first, _ in first }
        try HostError.require(devices[""] == nil && devices.count == rows.count && Set(rows.map { ObjectIdentifier($0.device) }).count == rows.count, .unsupported(.bluetooth))
        try HostError.require(rows.allSatisfy { row in reserved[ObjectIdentifier(row.device)].map { $0 == row.id } ?? true }, .superseded(.bluetooth))
        return devices
    }

    private func selected(_ id: String, matching pairing: BluetoothDevice.Pairing?) throws(HostError) -> AnyObject {
        try HostError.checkCancellation()
        let query = HostQuery.bluetoothDevice(id)
        let device = try query.require(devices()[id])
        try HostError.require(pairing == nil || pairing?.identity == ObjectIdentifier(device), .superseded(query))
        return device
    }

    private func read(_ id: String, matching identity: ObjectIdentifier) throws(HostError) -> BluetoothDevice {
        let value = try calls.read(id)
        try HostError.require(value.id == id && (value.pairing == nil || value.pairing?.identity == identity), .absent(.bluetoothDevice(id)))
        return value
    }

    private func reading(_ id: String, matching identity: ObjectIdentifier) throws(HostError) -> BluetoothDevice {
        try HostError.require(devices(reading: identity)[id].map(ObjectIdentifier.init) == identity, .absent(.bluetoothDevice(id)))
        return try read(id, matching: identity)
    }

    private actor Subscriptions {
        private nonisolated let thread: DedicatedRunLoopThread
        private let calls: Calls
        private let observer: Observer
        private var connections: Subscription?
        private var disconnections: [String: (identity: ObjectIdentifier, token: Subscription)] = [:]

        init(_ calls: Calls, observer: Observer) async {
            (self.calls, self.observer) = (calls, observer)
            thread = await DedicatedRunLoopThread(name: String(reflecting: BluetoothLinks.self))
        }

        isolated deinit {
            (connections, disconnections) = (nil, [:])
            extendLifetime(thread)
        }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe thread.asUnownedSerialExecutor() }

        func listen() throws(HostError) -> Bool {
            try HostError.checkCancellation()
            connections = connections ?? calls.connections(observer)
            return connections != nil
        }

        func register(_ samples: [Sample], for observation: Observation) throws(HostError) -> Set<String> {
            try HostError.checkCancellation()
            let invalidated = observer.takeInvalidations()
            disconnections = disconnections.filter { id, _ in invalidated?.contains(id) == false }
            let registrations = try samples.map { sample throws(HostError) -> (String, (identity: ObjectIdentifier, token: Subscription))? in
                let id = sample.value.id
                switch disconnections[id] {
                case _ where !sample.value.isConnected: return nil
                case let watch? where watch.identity == sample.identity: return (id, watch)
                case _ where sample.reserved: return nil
                default:
                    let token = calls.disconnection(id, observer)
                    try HostError.require(token?.identity == nil || token?.identity == sample.identity, .superseded(.bluetoothDevice(id)))
                    try HostError.require(token != nil || observation == .removal, .absent(.bluetoothDevice(id)))
                    return token.map { (id, (sample.identity, $0)) }
                }
            }.compactMap(\.self)
            let installed = Set(registrations.compactMap { id, watch in disconnections[id]?.token === watch.token ? nil : id })
            let retained = observation == .inventory ? [:] : disconnections.filter { id, _ in !samples.contains { $0.value.id == id } }
            disconnections = retained.merging(registrations) { _, watch in watch }
            return installed
        }
    }

    private func watched(_ samples: [Sample], for observation: Observation) async throws(HostError) -> [BluetoothDevice] {
        let registration = await Result { () async throws(HostError) in try await subscriptions.register(samples, for: observation) }
        switch registration {
        case .success(let installed):
            return try samples.map { sample throws(HostError) in
                try HostError.checkCancellation()
                let id = sample.value.id
                return try installed.contains(id) ? read(id, matching: sample.identity) : sample.value
            }
        case .failure(.absent(.bluetoothDevice(let id))):
            let query = HostQuery.bluetoothDevice(id)
            let index = try query.require(samples.firstIndex { $0.value.id == id })
            let identity = samples[index].identity
            let current = try reading(id, matching: identity)
            try HostError.require(!current.isConnected, .absent(query))
            var remaining = samples
            remaining[index] = Sample(value: current, identity: identity, reserved: false)
            return try await watched(remaining, for: observation)
        case .failure(let error): throw error
        }
    }

    private func watched(_ id: String, matching identity: ObjectIdentifier, for observation: Observation) async throws(HostError) -> BluetoothDevice {
        let value = try reading(id, matching: identity)
        switch observation {
        case .link(let requested) where value.isConnected == requested: return value
        case _ where !value.isConnected: return value
        default:
            let sample = Sample(value: value, identity: identity, reserved: false)
            return try await HostQuery.bluetoothDevice(id).require(watched([sample], for: observation).first)
        }
    }

    func inventory(observing: Bool = false) async throws(HostError) -> [BluetoothDevice] {
        try await worker { [self] () async throws(HostError) in
            let listening = try await observing ? subscriptions.listen() : false
            while !observing, let pending = busy.withLock({ $0.values.first?.released }) {
                _ = await pending.outcome()
                try HostError.checkCancellation()
            }
            let rows = try devices().sorted { left, right in left.key < right.key }
            try HostError.require(!observing || listening, .absent(.bluetooth))
            let samples = try rows.map { id, device throws(HostError) in
                try HostError.checkCancellation()
                let identity = ObjectIdentifier(device)
                let held = busy.withLock { $0[identity]?.snapshot }
                try HostError.require(observing || held == nil, .superseded(.bluetooth))
                let value: BluetoothDevice =
                    switch held {
                    case let snapshot?: snapshot
                    case nil: try read(id, matching: identity)
                    }
                return Sample(value: value, identity: identity, reserved: held != nil)
            }
            try HostError.checkCancellation()
            return try await observing ? watched(samples, for: .inventory) : samples.map(\.value)
        }
    }

    func linkChanges() -> some AsyncSequence<Result<[BluetoothDevice], HostError>, Never> & Sendable {
        observer.changes.stream(bufferingPolicy: .bufferingNewest(1)).readings { [self] in await Result { () async throws(HostError) in try await inventory(observing: true) } }
    }

    // --- [AUDIO] ------------------------------------------------------------------------

    func audioDevice(for route: AudioDevice.Route, id: String, matching pairing: BluetoothDevice.Pairing? = nil) async throws(HostError) -> AudioDevice? {
        try await worker(id) { [self] () async throws(HostError) in
            let original = try devices()[id]
            switch original {
            case let device? where pairing == nil || pairing?.identity == ObjectIdentifier(device):
                return try calls.audioDeviceID(device, route).flatMap { objectID throws(HostError) in
                    let candidate = try endpoint(objectID, for: route)
                    try HostError.checkCancellation()
                    return try candidate.flatMap { candidate throws(HostError) in
                        let current = try devices()[id]
                        let live = try current === device ? endpoint(objectID, for: route) : nil
                        try HostError.checkCancellation()
                        return live?.uid == candidate.uid && calls.audioDeviceID(device, route) == objectID ? live : nil
                    }
                }
            default: return nil
            }
        }
    }

    private func endpoint(_ objectID: AudioObjectID, for route: AudioDevice.Route) throws(HostError) -> AudioDevice? {
        let devices: [AudioDevice] = try objectID == kAudioObjectUnknown ? [] : calls.audioDevices()
        let matches = devices.filter { $0.objectID == objectID }
        let candidate = matches.count == 1 ? matches.first : nil
        return try candidate.flatMap { endpoint throws(HostError) in
            let direct = Accessory.Transport(audio: endpoint.transportType).isBluetooth && endpoint.classID != kAudioAggregateDeviceClassID && !endpoint.uid.isEmpty
            let unique = !devices.contains { $0.uid == endpoint.uid && $0.objectID != objectID }
            let usable = try direct && unique ? endpoint.isUsable(in: route.direction).get() : false
            return usable ? endpoint : nil
        }
    }

    // --- [SERIALIZATION] ----------------------------------------------------------------

    private func worker<Value: Sendable>(_ id: String? = nil, _ operation: @escaping @Sendable () async throws(HostError) -> Value) async throws(HostError) -> Value {
        try HostError.checkCancellation()
        let result = Deferred<Value, HostError>()
        let worker = Task(executorPreference: DispatchQueue.global(qos: .userInitiated)) { [locks] in
            let outcome = await Result { () async throws(HostError) in
                try HostError.checkCancellation()
                return switch id {
                case let id?: try await locks.withLock(for: id, operation)
                case nil: try await operation()
                }
            }
            result.resolve(with: outcome)
        }
        return try await withTaskCancellationHandler { () async throws(HostError) in
            try await result.value()
        } onCancel: {
            worker.cancel()
        }
    }

    private func request<Value: Sendable, C: Clock<Duration>>(
        _ id: String, until deadline: C.Instant, clock: C, _ operation: @escaping @Sendable () async throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        let response = try await Task.withDeadline(at: deadline, clock: clock) { [self] () async throws(HostError) in try await worker(id, operation) }
        try HostError.checkCancellation()
        return try HostError.require(response, or: .timedOut(.bluetoothDevice(id)))
    }

    private func admitted<Value: Sendable>(
        _ id: String, of device: AnyObject, for observation: Observation, wakes: Broadcast<Void>, satisfied: (BluetoothDevice) throws(HostError) -> Value? = { _ in nil },
        _ operation: (ObjectIdentifier) throws(HostError) -> Value?
    ) async throws(HostError) -> Value {
        let identity = ObjectIdentifier(device)
        defer { extendLifetime(device) }
        let listening = try await subscriptions.listen()
        try HostError.require(observation == .removal || listening, .absent(.bluetooth))
        var updates = wakes.stream(initial: [()], bufferingPolicy: .bufferingNewest(1)).makeAsyncIterator()
        while await updates.next(isolation: nil) != nil {
            observer.prepare(id, wakes: wakes)
            let current = try await watched(id, matching: identity, for: observation)
            try HostError.checkCancellation()
            switch try satisfied(current) {
            case let value?: return value
            case nil:
                busy.withLock { $0[identity] = (current, Deferred()) }
                defer {
                    busy.withLock { $0.removeValue(forKey: identity) }?.released.resolve()
                    observer.changes.yield(())
                }
                switch try operation(identity) {
                case let value?: return value
                case nil: wakes.yield(())
                }
            }
        }
        throw .cancelled
    }

    // --- [CONNECTIONS] ------------------------------------------------------------------

    private enum Connection: Sendable {
        case confirmed(BluetoothDevice)
        case submitted(IOReturn)
    }

    private static let slot = Duration.seconds(BluetoothGetSecondsFromSlots(1))

    static func pageTimeout(for remaining: Duration) -> BluetoothHCIPageTimeout {
        let budget = min(max(.zero, remaining), slot * Int(BluetoothHCIPageTimeout.max))
        let whole = Int(budget / slot)
        return BluetoothHCIPageTimeout(whole + (slot * whole < budget ? 1 : 0))
    }

    func setConnected<C: Clock<Duration>>(
        _ connected: Bool, _ id: String, matching pairing: BluetoothDevice.Pairing? = nil, until deadline: C.Instant, clock: C
    ) async throws(HostError) -> BluetoothDevice {
        let submission = Mutex<(status: IOReturn, reading: Result<BluetoothDevice, HostError>?)?>(nil)
        do throws(HostError) {
            return try await request(id, until: deadline, clock: clock) { [self] () async throws(HostError) in
                try await connect(connected, id, matching: pairing, until: deadline, clock: clock) { status, reading in
                    submission.withLock { held in held = (status, reading?.failure == .cancelled ? held?.reading ?? reading : reading) }
                }
            }
        } catch {
            let (code, reading) = try HostError.require(submission.withLock(\.self), or: error)
            let status = MachStatus(code)
            let cause = error == .mach(.bluetoothDevice(id), status) || error == reading?.failure ? nil : error
            throw HostError.bluetoothLink(address: id, requested: connected, status: status, readBack: reading ?? .failure(error)).adding([cause])
        }
    }

    private func connect<C: Clock<Duration>>(
        _ connected: Bool, _ id: String, matching pairing: BluetoothDevice.Pairing?, until deadline: C.Instant, clock: C,
        record: @escaping @Sendable (IOReturn, Result<BluetoothDevice, HostError>?) -> Void
    ) async throws(HostError) -> BluetoothDevice {
        let query = HostQuery.bluetoothDevice(id)
        let device = try selected(id, matching: pairing)
        defer { extendLifetime(device) }
        let identity = ObjectIdentifier(device)
        let initial = try read(id, matching: identity)
        try HostError.checkCancellation()
        func satisfied(_ current: BluetoothDevice) throws(HostError) -> Connection? {
            let ready = current.isConnected == connected
            try HostError.require(ready || current.canSetConnected, .unsupported(query))
            return ready ? .confirmed(current) : nil
        }
        switch try satisfied(initial) {
        case .some: return initial
        case nil:
            let wakes = Broadcast<Void>()
            let updates = wakes.stream(bufferingPolicy: .bufferingNewest(1))
            defer { observer.withdraw(id) }
            let connection: Connection = try await admitted(id, of: device, for: .link(connected), wakes: wakes, satisfied: satisfied) { identity throws(HostError) in
                let status = try calls.link(id, identity, connected) { () throws(HostError) in
                    let remaining = clock.now.duration(to: deadline)
                    return try observer.admit(id, remaining: remaining) ? Self.pageTimeout(for: remaining) : nil
                }
                return try status.map { status throws(HostError) in
                    record(status, nil)
                    let answer = withTaskCancellationShield { Result { () throws(HostError) in try reading(id, matching: identity) } }
                    record(status, answer)
                    let concurrentOpen = connected && status == kIOBluetoothConnectionAlreadyExists && answer.success?.isConnected == true
                    try HostError.require(status == kIOReturnSuccess || concurrentOpen, .mach(query, MachStatus(status)))
                    let first = try answer.get()
                    return first.isConnected == connected ? .confirmed(first) : .submitted(status)
                }
            }
            switch connection {
            case .confirmed(let value): return value
            case .submitted(let status):
                let settled = await updates.map { [self] _ in
                    let sample = await Result { () async throws(HostError) in try await watched(id, matching: identity, for: .link(connected)) }
                    record(status, sample)
                    return sample
                }.first { $0.failure != nil || $0.success?.isConnected == connected }
                return try HostError.require(settled, or: .cancelled).get()
            }
        }
    }

    // --- [PAIRING_REMOVAL] --------------------------------------------------------------

    func forget<C: Clock<Duration>>(_ id: String, matching pairing: BluetoothDevice.Pairing? = nil, until deadline: C.Instant, clock: C) async throws(HostError) {
        let pending = Mutex(false)
        do throws(HostError) {
            try await request(id, until: deadline, clock: clock) { [self] () async throws(HostError) in try await remove(id, matching: pairing, until: deadline, clock: clock, pending: pending) }
        } catch { throw pending.withLock(\.self) ? .unconfirmedBluetoothRemoval(address: id, cause: error) : error }
    }

    private func remove<C: Clock<Duration>>(_ id: String, matching pairing: BluetoothDevice.Pairing?, until deadline: C.Instant, clock: C, pending: borrowing Mutex<Bool>) async throws(HostError) {
        let query = HostQuery.bluetoothDevice(id)
        let device = try selected(id, matching: pairing)
        let changes = Broadcast<Void>()
        defer { observer.withdraw(id) }
        let removal: BluetoothPairingRemoval = try await admitted(id, of: device, for: .removal, wakes: changes) { identity throws(HostError) in
            let result = try calls.remove(id, identity) { () throws(HostError) in
                let remaining = clock.now.duration(to: deadline)
                return try pending.withLock { submitted throws(HostError) in
                    try HostError.require(!submitted, .bluetoothRemovalFailed(address: id))
                    submitted = try observer.admit(id, remaining: remaining)
                    return submitted
                }
            }
            try HostError.require(result != nil || !pending.withLock(\.self), .absent(query))
            pending.withLock { $0 = result == .submitted }
            return result
        }
        switch removal {
        case .unavailable: throw .unsupported(query)
        case .failed: throw .bluetoothRemovalFailed(address: id)
        case .submitted:
            let start = clock.now
            while let wakes = try pendingRemoval(id, of: device, changes: changes) {
                let now = clock.now
                try HostError.require(now < deadline, .timedOut(query))
                let remaining = now.duration(to: deadline)
                let interval = max(Self.slot, clock.minimumResolution, min(start.duration(to: now), remaining / 2))
                let next = now.advanced(by: min(interval, remaining))
                _ = await Task.withDeadline(at: next, clock: clock) { await wakes.first { _ in true } }
            }
            observer.invalidate(id)
        }
    }

    private func pendingRemoval(_ id: String, of device: AnyObject, changes: Broadcast<Void>) throws(HostError) -> AsyncStream<Void>? {
        try HostError.checkCancellation()
        let wakes = changes.stream(bufferingPolicy: .bufferingNewest(1))
        let inventory = try devices()
        let selected = inventory[id]
        try HostError.require(selected === device || selected == nil && !inventory.values.contains { $0 === device }, .superseded(.bluetoothDevice(id)))
        let paired = try calls.isPaired(device)
        return selected != nil || paired ? wakes : nil
    }
}
