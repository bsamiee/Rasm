private import AppKit
private import AsyncAlgorithms
internal import Concurrency
private import Disks
private import Files
internal import Foundation
internal import HIDDevices
internal import Host
private import Hosting
internal import IdentifiedCollections
internal import Observation
private import OrderedCollections
internal import Tagged
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Devices {
    nonisolated struct Facts: Sendable {
        var model: String?
        var chip: String?
        var system: String?
        var startupDisk: String?
        var serialNumber: String?
        let memory = ProcessInfo.processInfo.physicalMemory
    }

    nonisolated struct Timing: Sendable {
        var request: Duration = .seconds(3)
        var connection: Duration = .seconds(15)
        var confirmation: Duration = .milliseconds(400)
        var saving: Duration = .seconds(1)
        var capacity = 512
        var services = DeviceRefreshPolicy()
        var minimumSignal = -80
        var switchingMargin = 10
        var proximityLifetime: Duration = .seconds(30)
        var telemetryRefresh: Duration = .seconds(300)
    }

    let timing: Timing
    nonisolated let events = Broadcast<(id: Device.ID, event: HIDConnection.Event)>()
    nonisolated let failures = Broadcast<(connectionID: HIDConnection.ID, error: DeviceError)>()
    private let changes = Broadcast<(previous: Device?, current: Device)>()
    private let file: JSONFile<[Device.Record]>
    @ObservationIgnored weak var session: Session?
    @ObservationIgnored var attached: [HIDDiscovery.Attachment.ID: Set<UInt64>] = [:]
    @ObservationIgnored var nearby: BluetoothPeripheral.Advertisement?
    private(set) var all: IdentifiedArrayOf<Device> = []
    private(set) var facts = Facts()
    private var recent: OrderedSet<Device.ID> = []
    var audio: [AudioDevice] = []
    let selections = SharedTasks<String, AudioDevice, HostError>()
    var output: AudioDevice?
    var input: AudioDevice?

    init(directory: URL = AppIdentity.current.state, timing: Timing = Timing()) {
        file = JSONFile(directory.appending(component: "devices.json"))
        self.timing = timing
    }

    var mac: Device? { all.first { $0.kind == .mac } }
    var lastUsed: Device.ID? { recent.last { all[id: $0]?.isConnected == true } ?? all.first { $0.isPointing && $0.isConnected && $0.battery != nil }?.id }
    func lastUsed(_ kind: Device.Kind) -> Device.ID? { recent.last { id in all[id: id]?.kind == kind && all[id: id]?.isConnected == true } }

    func used(_ id: Device.ID) {
        switch all[id: id] {
        case let device? where device.isConnected && recent.last != id:
            recent.remove(id)
            recent.append(id)
        default: break
        }
    }

    func device(for senderID: UInt64) -> Device.ID? {
        var matches = all.lazy.filter { senderID != 0 && $0.interfaces.values.contains { $0.serviceIDs.contains(senderID) } }.makeIterator()
        let first = matches.next()
        return matches.next() == nil ? first?.id : nil
    }

    func reports() -> AsyncStream<(id: Device.ID, event: HIDConnection.Event)> { events.stream() }
    func reportFailures() -> AsyncStream<(connectionID: HIDConnection.ID, error: DeviceError)> { failures.stream() }
    func transitions() -> AsyncStream<(previous: Device?, current: Device)> { changes.stream(initial: all.map { (nil, $0) }) }

    func refreshes() -> some AsyncSequence<Void, Never> & Sendable {
        let refresh = AsyncTimerSequence(interval: timing.telemetryRefresh, clock: SuspendingClock()).map { _ in () }
        return merge(NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didWake), refresh)
    }

    func observeLatest<Value: Sendable>(_ changes: some AsyncSequence<Value, Never> & Sendable, during operation: @escaping @MainActor (Value) async -> Void) async {
        var active: Task<Void, Never>?
        defer {
            active?.cancel()
            await active?.value
        }
        await changes.prefix { _ in !Task.isCancelled }.forEach { value in
            active?.cancel()
            await active?.value
            active = Task.isCancelled ? nil : Task { await operation(value) }
        }
    }

    func observe<Key: Hashable & Sendable, Value: Equatable & Sendable>(
        _ snapshots: some AsyncSequence<[Key: Value], Never> & Sendable, removed: @MainActor (Key) -> Void = { _ in }, during operation: @escaping @MainActor (Key, Value) async -> Void
    ) async {
        var known: Set<Key> = []
        var subscriptions: [Key: (value: Value, task: Task<Void, Never>)] = [:]
        func retire(except current: [Key: Value]) async {
            let retired = subscriptions.filter { current[$0.key] != $0.value.value }
            retired.values.forEach { $0.task.cancel() }
            await withTaskCancellationShield { await retired.values.async.forEach { await $0.task.value } }
            known.subtracting(current.keys).forEach(removed)
            known = Set(current.keys)
        }
        defer { await retire(except: [:]) }
        await snapshots.prefix { _ in !Task.isCancelled }.forEach { current in
            await retire(except: current)
            let added = current.filter { !Task.isCancelled && subscriptions[$0.key] == nil }
            let started = added.mapKeyedValues { key, value in
                let task = Task { @MainActor in
                    defer { subscriptions[key] = nil }
                    await operation(key, value)
                }
                return (value: value, task: task)
            }
            subscriptions.merge(started, uniquingKeysWith: { existing, _ in existing })
        }
    }

    func history(for id: Device.ID, part: Battery.Part) -> [Battery] {
        let cutoff = Date.now.addingTimeInterval(-Battery.retention)
        return all[id: id]?.record.samples[part]?.filter { $0.date >= cutoff } ?? []
    }

    // --- [INVENTORY]

    func identify(
        _ identities: Set<Device.Identity>, kind: Device.Kind, name: String?, model: Device.Model? = nil, builtIn: Bool = false, registryID: UInt64? = nil,
        power: PowerSources.Accessory.Identity? = nil
    ) -> Device {
        let candidates = all.filter { row in
            let sameAttachment = registryID.map { registry in row.interfaces.values.contains { $0.position == nil && $0.registryID == registry } } == true
            let samePeripheral = row.advertisement.map { identities.contains(.peripheral($0.peripheral.id)) } == true
            let sameSource = power.flatMap { row.power?.matches($0) } == true
            return (sameAttachment || samePeripheral || sameSource || !row.record.identities.isDisjoint(with: identities)) && row.record.accepts(identities)
        }
        let compatible = candidates.allSatisfy { row in candidates.allSatisfy { row.record.accepts($0.record.identities) } }
        let owners = compatible ? candidates : candidates.filter { $0.record.identities == identities }
        let title = name.flatMap { $0.isEmpty ? nil : $0 }
        var row = owners.first ?? Device(record: .init(id: Tagged(UUID()), identities: identities, kind: kind, title: title ?? kind.rawValue.localizedCapitalized, model: model, isBuiltIn: builtIn))
        owners.dropFirst().forEach { prior in
            row.incorporate(prior)
            all.remove(id: prior.id)
            recent.remove(prior.id)
            changes.yield((prior, Device(record: prior.record, alias: prior.alias)))
        }
        row.record.identities.formUnion(identities)
        row.record.kind =
            switch (row.kind, kind) {
            case (_, .other): row.kind
            case (.other, _), (.mouse, .trackpad), (_, .phone), (_, .tablet), (_, .watch): kind
            default: row.kind
            }
        row.record.model = row.model ?? model
        row.record.title = title ?? row.record.title
        row.record.isBuiltIn = row.isBuiltIn || builtIn
        return row
    }

    func update(_ id: Device.ID, _ edit: (inout Device) -> Void) {
        switch all[id: id] {
        case var row?:
            edit(&row)
            publish(row)
        case nil: break
        }
    }

    func publish(_ value: Device) {
        var row = value
        let prior = all[id: row.id]
        row.alias = session?.store.preferences.devices.names[row.id]
        let changed = row.connection != prior?.connection
        let seen: Date? = changed && row.connection != .away ? .now : nil
        let sample = row.live.values.lazy.flatMap(\.values).map(\.date).max()
        row.record.lastSeen = [seen, sample, row.advertisement?.observedAt, row.lastSeen].compactMap(\.self).max()
        all[id: row.id] = row.record.identities.isEmpty && row.connection == .away ? nil : row
        changes.yield((prior, row))
    }

    func report(_ error: any Error) {
        switch error {
        case is CancellationError, HostError.cancelled, DeviceError.cancelled: break
        default: session?.report(error)
        }
    }

    func reading<Value, Failure: Error>(_ result: Result<Value, Failure>) -> Value? {
        switch result {
        case .success(let value): return value
        case .failure(let error):
            report(error)
            return nil
        }
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        defer {
            session.usage.present([])
            events.finish()
            failures.finish()
            changes.finish()
            self.session = nil
        }
        let restored = reading(await Self.read(file))
        let aliases = session.store.preferences.devices.names
        let initial = restored?.map { Device(record: $0, alias: aliases[$0.id]) } ?? []
        all = IdentifiedArray(initial, uniquingIDsWith: { prior, _ in prior })
        all.forEach { changes.yield((nil, $0)) }
        let process = ProcessInfo.processInfo
        func fact(_ read: () throws(any Error) -> String?) -> String? { reading(Result(catching: read)) ?? nil }
        facts = Facts(
            model: fact { try process.marketingModelName } ?? fact { try process.modelIdentifier }, chip: fact { try process.chipBrand }, system: fact { try process.operatingSystemProductVersion },
            startupDisk: fact { try Disk(mountedAt: URL(filePath: "/")).volume.name }, serialNumber: fact { try process.serialNumber })
        let title = fact { try process.computerName } ?? facts.model ?? fact { try process.nodeName }
        publish(identify([.computer], kind: .mac, name: title, builtIn: true))
        async let power: Void = observePower()
        async let links: Void = observeBluetooth(session.access)
        async let mobile: Void = observeMobile(session.access)
        async let sound: Void = observeAudio(session)
        async let input: Void = observeInput(session.access)
        async let archive = saveChanges(after: restored)
        async let presence: Void = observePresence(session.usage)
        async let profiles: Void = registerPointers(in: session.store)
        await Observations { session.store.preferences.devices.names }.removeDuplicates().forEach { names in self.all.filter { $0.alias != names[$0.id] }.forEach(self.publish) }
        _ = await (power, links, mobile, sound, input, presence, profiles)
        let previous = await archive
        await withTaskCancellationShield { do { try await persist(after: previous) } catch { session.report(error) } }
    }

    private func observePresence(_ usage: Usage) async { await Observations { [self] in Set(all.lazy.filter(\.isConnected).map(\.id)) }.removeDuplicates().forEach { usage.present($0) } }

    private func registerPointers(in store: SettingsStore) async {
        let pointers = Observations { [self] in
            let units = all.lazy.filter { $0.isPointing && !$0.record.identities.isEmpty }
            return Dictionary(uniqueKeysWithValues: units.compactMap { row in row.model.map { (row.id, $0) } })
        }.removeDuplicates()
        let profiles = Observations { store.preferences.profiles }.removeDuplicates()
        await combineLatest(pointers, profiles).forEach { inventory, _ in
            var current = store.preferences.profiles
            self.all.filter { inventory.keys.contains($0.id) }.forEach { row in
                let peers = inventory.compactMap { id, model in id != row.id && model == row.model && self.all[id: id]?.kind == row.kind ? id : nil }
                current.register(row.id, peers: Set(peers))
            }
            store.preferences.profiles = current
        }
    }

    // --- [PERSISTENCE]

    private var records: [Device.Record] { all.compactMap { $0.record.identities.isEmpty ? nil : $0.record } }

    private func saveChanges(after initial: [Device.Record]?) async -> [Device.Record]? {
        switch initial {
        case nil: return nil
        case var previous?:
            await Observations { [self] in records }.removeDuplicates().drop { $0 == initial }.debounce(for: timing.saving).forEach { snapshot in
                do throws(FileError) {
                    try await Self.write(snapshot, to: self.file)
                    previous = snapshot
                } catch { self.session?.report(error) }
            }
            return previous
        }
    }

    private func persist(after previous: [Device.Record]?) async throws(FileError) {
        let snapshot = records
        switch previous {
        case let initial? where initial != snapshot: try await Self.write(snapshot, to: file)
        default: break
        }
    }

    @concurrent private static func read(_ file: JSONFile<[Device.Record]>) async -> Result<[Device.Record], FileError> { Result { () throws(FileError) in try file.read() ?? [] } }

    @concurrent private static func write(_ snapshot: [Device.Record], to file: JSONFile<[Device.Record]>) async throws(FileError) { try file.write(snapshot) }
}
