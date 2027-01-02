private import Algorithms
private import AppKit
private import AsyncAlgorithms
internal import Concurrency
private import Containers
private import Files
internal import Foundation
internal import HIDDevices
internal import Host
private import Hosting
internal import IdentifiedCollections
internal import Observation
private import OrderedCollections
internal import Pointer
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Devices {
    let timing: Timing
    let inventory: DeviceInventory<Device.ID>
    nonisolated let events = Broadcast<(id: Device.ID, event: HIDConnection.Event)>()
    nonisolated let axes = Broadcast<(id: Device.ID, instance: UInt64, sample: MotionDecoder.Sample)>()
    nonisolated let failures = Broadcast<(connectionID: HIDConnection.ID, error: DeviceError)>()
    let changes = Broadcast<(previous: Device?, current: Device)>()
    private let file: DocumentModel<[Accessory.Record<Device.ID>]>
    @ObservationIgnored weak var session: Session?
    @ObservationIgnored var decoders: [HIDConnection.ID: MotionDecoder] = [:]
    @ObservationIgnored var attached: [HIDDiscovery.Attachment.ID: Set<UInt64>] = [:]
    private(set) var all: IdentifiedArrayOf<Device> = []
    private(set) var serviceOwners: [UInt64: Device.ID] = [:]
    private(set) var facts = ProcessInfo.Hardware()
    private var recent: OrderedSet<Device.ID> = []
    var audio: [AudioDevice] = []
    var output: AudioDevice?
    var input: AudioDevice?

    init(archive: URL = AppIdentity.current.state.appending(component: "devices.json"), timing: Timing = Timing()) {
        file = DocumentModel(.file(archive), initial: [], options: .init(autosavingDelay: timing.saving))
        self.timing = timing
        inventory = DeviceInventory(retaining: timing.batteryHistory, preferring: Battery.Source.precedence)
    }

    var mac: Device? { all.first { $0.kind == .mac } }
    var lastUsed: Device.ID? { recent.last { all[id: $0]?.isConnected == true } ?? all.first { $0.isPointing && $0.isConnected && $0.battery != nil }?.id }
    func lastUsed(_ kind: DeviceModel.Category) -> Device.ID? { recent.last { id in all[id: id]?.kind == kind && all[id: id]?.isConnected == true } }

    func used(_ id: Device.ID) {
        let isSettled = recent.last == id || all[id: id]?.isConnected != true
        recent = isSettled ? recent : OrderedSet(chain(recent.filter { $0 != id }, CollectionOfOne(id)))
    }

    func device(for senderID: UInt64) -> Device.ID? { serviceOwners[senderID] }

    var wakes: some AsyncSequence<Void, Never> & Sendable { NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didWake) }

    func history(for id: Device.ID, part: BatteryLevel.Part) -> [Battery] {
        let cutoff = Date.now.addingTimeInterval(-timing.batteryHistory)
        return all[id: id]?.record.history.samples(for: part, since: cutoff) ?? []
    }

    // --- [INVENTORY]

    @discardableResult func receive(_ observation: DeviceInventory<Device.ID>.Observation, at date: Date = .now) -> DeviceInventory<Device.ID>.Entry {
        let (entry, replaced) = observation.resolve(in: all.lazy.map(\.entry), assigning: Tagged(UUID()), using: inventory, at: date)
        replaced.compactMap { all.remove(id: $0) }.forEach { prior in
            recent.remove(prior.id)
            changes.yield((prior, Device(entry: .init(prior.record), alias: prior.alias)))
            session?.replace(prior.id, with: entry.id)
        }
        publish(Device(entry: entry), merged: !replaced.isEmpty)
        return entry
    }

    func update(_ id: Device.ID, _ edit: (inout Device) -> Void) { update(where: { $0.id == id }, edit) }

    func update(where matches: (Device) -> Bool, _ edit: (inout Device) -> Void) {
        all.filter(matches).forEach { prior in
            var row = prior
            edit(&row)
            publish(row)
        }
    }

    func publish(_ value: Device, merged: Bool = false) {
        var row = value
        let prior = all[id: row.id]
        row.alias = session?.store.devices.names[row.id]
        row.entry.seen(since: prior?.connection)
        all[id: row.id] = row.record.identities.isEmpty && row.connection == .away ? nil : row
        let changed = merged || (prior?.serviceIDs ?? []) != row.serviceIDs
        serviceOwners = changed ? DeviceInventory<Device.ID>.serviceOwners(in: all.lazy.map(\.entry)) : serviceOwners
        changes.yield((prior, row))
    }

    func reading<Value, Failure: Error>(_ result: Result<Value, Failure>) -> Value? {
        switch result {
        case .success(let value): return value
        case .failure(let error):
            session?.report(error)
            return nil
        }
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        defer {
            session.usage.present([])
            events.finish()
            axes.finish()
            failures.finish()
            changes.finish()
            self.session = nil
        }
        async let hardware = ProcessInfo.Hardware.current()
        let aliases = session.store.devices.names
        let cutoff = Date.now.addingTimeInterval(-timing.batteryHistory)
        all = IdentifiedArray(
            file.value.map { record in
                var saved = record
                saved.history.trim(before: cutoff)
                return Device(entry: .init(saved), alias: aliases[record.id])
            }, uniquingIDsWith: { prior, _ in prior })
        all.forEach { changes.yield((nil, $0)) }
        let system = await hardware
        facts = system.facts
        system.failures.forEach(session.report)
        receive(.init(identities: [.computer], category: .mac, title: system.title, code: system.facts.code, builtIn: true))
        async let power: Void = observePower()
        async let links: Void = observeBluetooth(session.access)
        async let mobile: Void = observeMobile(session.access)
        async let sound: Void = observeAudio(session)
        async let input: Void = observeInput(session.access)
        async let archive: Void = file.run { error in session.report(error) }
        async let snapshots: Void = Observations { [self] in records }.removeDuplicates().forEach { [self] in file.value = $0 }
        async let connected: Void = observeConnectedDevices(session.usage)
        async let profiles: Void = registerPointers(in: session.store)
        async let documents: Void = Observations { session.store.url }.removeDuplicates().forEach { _ in self.all.forEach { row in row.record.formerIDs.forEach { session.replace($0, with: row.id) } }
        }
        await Observations { session.store.devices.names }.removeDuplicates().forEach { names in self.all.filter { $0.alias != names[$0.id] }.forEach { self.publish($0) } }
        _ = await (power, links, mobile, sound, input, connected, profiles, archive, snapshots, documents)
        file.value = records
        await withTaskCancellationShield { do throws(FileError) { try await file.save() } catch { session.report(error) } }
    }

    private func observeConnectedDevices(_ usage: Usage) async { await Observations { [self] in Set(all.lazy.filter(\.isConnected).map(\.id)) }.removeDuplicates().forEach { usage.present($0) } }

    private func registerPointers(in store: DocumentModel<Preferences>) async {
        let pointers = Observations { [self] in
            let groups = all.filter { $0.isPointing && !$0.record.identities.isEmpty && $0.model != nil }.grouped(by: \.model).values
            return (peers: groups.map { Set($0.map(\.id)) }, profiles: store.profiles)
        }
        await pointers.forEach { observed in observed.peers.forEach { store.profiles.register($0) } }
    }

    private var records: [Accessory.Record<Device.ID>] { all.lazy.map(\.record).filter { !$0.identities.isEmpty } }
}
