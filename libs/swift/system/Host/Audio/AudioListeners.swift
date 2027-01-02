internal import AsyncAlgorithms
private import CDarwin.CoreAudio
internal import Concurrency
internal import CoreAudio
internal import Dispatch
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe actor AudioListeners {
    enum Reading: Equatable, Sendable {
        case device
        case output
        case selection(AudioDevice.Route)
        case listening(AudioDevice)
        case earPlacement(AudioDevice)
        case process

        var endpoint: AudioDevice? {
            switch self {
            case .listening(let device), .earPlacement(let device): device
            case .device, .output, .selection, .process: nil
            }
        }
    }

    final class Claim: Sendable {
        let wakes: AsyncStream<Void>
        let wake: AsyncStream<Void>.Continuation
        fileprivate let id = UUID()
        private let owner: AudioListeners

        init(_ owner: AudioListeners, observing: Bool = false) {
            self.owner = owner
            (wakes, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            wake.onTermination = observing ? { @Sendable [id, weak owner] _ in owner?.withdraw(id) } : nil
        }

        deinit { owner.withdraw(id) }

        fileprivate func project<Value: Sendable>(
            on listeners: isolated AudioListeners, _ system: AudioSystem, _ discover: Bool, _ root: AudioHardware.Address, _ reading: Reading, read: (AudioSystem) throws(HostError) -> Value,
            publish: (UInt64, Result<Value, HostError>) -> Void
        ) {
            let cleanup = listeners.claims[id]?.cleanup.take()
            let result = Result { () throws(HostError) -> Value? in
                let expanded = try discover ? listeners.expand(self, root, reading, system) : false
                let sample: Value? = try expanded ? nil : .some(read(system))
                try listeners.require(self, for: root.query)
                return sample
            }
            switch result {
            case .success(nil):
                listeners.claims[id]?.cleanup = cleanup
                listeners.enqueue { [id] in $0.project([id]) }
            case .success(let value?):
                let samples: [Result<Value, HostError>?] = [cleanup.map(Result.failure), .success(value)]
                samples.compactMap { $0 }.forEach { publish(listeners.generation, $0) }
                wake.yield()
            case .failure(let error):
                let invalidated = reading.endpoint != nil && (error == .absent(.audioDevices) || error == .superseded(.audioDevices))
                switch listeners.claims[id]?.addresses {
                case let coverage? where coverage.contains(.restarts) && !invalidated:
                    publish(listeners.generation, .failure(error.adding([cleanup])))
                    wake.yield()
                default:
                    let retired = listeners.release(id)
                    publish(listeners.generation, .failure(error.adding([cleanup, retired])))
                    wake.yield()
                    wake.finish()
                }
            }
        }

        func finish() async -> HostError? {
            defer { wake.finish() }
            return await withTaskCancellationShield { await owner.release(id) }
        }

        func close() async throws(HostError) { try await finish()?.raise() }
    }

    struct Signal: Equatable, Sendable {
        let id: UUID
        let revision: UInt64
    }

    private struct Signals: Sendable {
        var generation: UInt64 = 0
        var restart: UUID?
        var pending: [UUID: (address: AudioHardware.Address, count: UInt64)] = [:]

        var restarting: Bool { restart.flatMap { pending[$0] } != nil }

        mutating func install(_ address: AudioHardware.Address, _ id: UUID) {
            restart = address == .restarts ? id : restart
            generation &+= restart == id ? pending[id]?.count ?? 0 : 0
        }

        mutating func record(_ address: AudioHardware.Address, _ id: UUID) -> Bool {
            let schedule = pending.isEmpty
            pending[id] = (address, (pending[id]?.count ?? 0) &+ 1)
            generation &+= restart == id ? 1 : 0
            return schedule
        }
    }

    nonisolated let hardware: AudioHardware
    nonisolated let devices = AsyncLock(keyedBy: String.self)
    nonisolated let routes = AsyncLock(keyedBy: AudioDevice.Route.self)
    nonisolated let choices = Mutex<[HostQuery: Deferred<Void, Never>]>([:])
    nonisolated let selections = SharedTasks<AudioSystem.Selection, AudioDevice, HostError>()
    nonisolated let edits = Mutex<[String: (owner: ObjectIdentifier, state: AudioOutput.Edit.State, claim: Claim)]>([:])
    private let queue = DispatchSerialQueue(label: String(reflecting: AudioListeners.self))
    private nonisolated let signals = Mutex(Signals())
    private var claims: [UUID: (addresses: Set<AudioHardware.Address>, wake: AsyncStream<Void>.Continuation, cleanup: HostError?)] = [:]
    private var installed: [AudioHardware.Address: (id: UUID?, revision: UInt64, remove: @Sendable () throws(any Error) -> Void)] = [:]
    private var readers: [UUID: @Sendable (isolated AudioListeners, AudioSystem, Bool) -> Void] = [:]

    init(_ hardware: AudioHardware) { self.hardware = hardware }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }
    nonisolated var generation: UInt64 { signals.withLock(\.generation) }

    func require(_ claim: Claim, for query: HostQuery) throws(HostError) {
        try HostError.require(claims[claim.id]?.addresses.contains(.restarts) == true && !signals.withLock(\.restarting), .superseded(query))
    }

    func coverage<Value: Sendable>(_ claim: Claim, for query: HostQuery, _ use: @Sendable ([AudioHardware.Address: Signal]) throws(HostError) -> Value) throws(HostError) -> Value {
        let addresses = try HostError.require(claims[claim.id]?.addresses, or: .superseded(query))
        try HostError.require(addresses.contains(.restarts), .superseded(query))
        return try signals.withLock { state throws(HostError) in
            try HostError.require(!state.restarting, .superseded(query))
            let observations = try addresses.map { address throws(HostError) in
                let entry = try HostError.require(installed[address], or: .superseded(query))
                let id = try HostError.require(entry.id, or: .superseded(query))
                return (address, Signal(id: id, revision: entry.revision &+ (state.pending[id]?.count ?? 0)))
            }
            return try use(Dictionary(uniqueKeysWithValues: observations))
        }
    }

    func reconcile(_ claim: Claim, at address: AudioHardware.Address) {
        let addresses = claims[claim.id]?.addresses ?? []
        let affected = readers.keys.filter { addresses.contains(.restarts) && claims[$0]?.addresses.contains(address) == true }
        project(affected, discover: address.changesConfiguration)
    }

    private nonisolated func enqueue(_ work: @escaping @Sendable (isolated AudioListeners) -> Void) { queue.async { [self] in assumeIsolated(work) } }

    nonisolated func subscribe<Value: Sendable>(
        _ claim: Claim, to root: AudioHardware.Address, reading: Reading, _ read: @escaping @Sendable (AudioSystem) throws(HostError) -> Value,
        publish: @escaping @Sendable (UInt64, Result<Value, HostError>) -> Void
    ) {
        enqueue { [claim] owner in
            owner.readers[claim.id] = { [weak claim] listeners, system, discover in claim?.project(on: listeners, system, discover, root, reading, read: read, publish: publish) }
            owner.project([claim.id])
        }
    }

    private func expand(_ claim: Claim, _ root: AudioHardware.Address, _ reading: Reading, _ system: AudioSystem) throws(HostError) -> Bool {
        try HostError.require(reading.endpoint.map { $0.generation == generation } ?? true, .superseded(.audioDevices))
        try follow(claim, root)
        let objects =
            switch reading.endpoint {
            case let device?: [device.objectID]
            case nil: try system.objects(at: root).filter { $0 != kAudioObjectUnknown }
            }
        do throws(HostError) { return try observe(claim, root, objects: objects, reading: reading, in: system) } catch {
            let gone = AudioStatus(kAudioHardwareBadObjectError)
            try HostError.require(error == .audio(.audioDevices, gone) || error == .audio(.audioProcesses, gone), error)
            let current = try system.objects(at: root, fresh: true).filter { $0 != kAudioObjectUnknown }
            try HostError.require(reading.endpoint == nil, objects.contains(where: current.contains) ? error : .absent(.audioDevices))
            try HostError.require(objects != current, error)
            return true
        }
    }

    private func project(_ ids: [UUID], discover: Bool = true) {
        lazy var system = AudioSystem(hardware.snapshot(), listeners: self)
        ids.forEach { readers[$0]?(self, system, discover) }
    }

    func observe(_ claim: Claim, _ root: AudioHardware.Address, objects: [AudioObjectID], reading: Reading, in system: AudioSystem) throws(HostError) -> Bool {
        let members = try objects.map { id throws(HostError) in try properties(of: id, for: reading, in: system) }.flatMap(\.self)
        return try follow(claim, root, members: members)
    }

    private func properties(of id: AudioObjectID, for reading: Reading, in system: AudioSystem) throws(HostError) -> [AudioHardware.Address] {
        let hardware = system.hardware
        func global(_ selector: AudioObjectPropertySelector) -> AudioHardware.Address { .init(selector, of: id) }
        lazy var common = [kAudioDevicePropertyDeviceUID, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceHasChanged, kAudioDevicePropertyTransportType].map(global)
        let streams = [kAudioDevicePropertyStreams, kAudioDevicePropertyStreamConfiguration]
        let layout = [kAudioDevicePropertyPreferredChannelLayout, kAudioDevicePropertyPreferredChannelsForStereo]
        func accessory(_ device: AudioDevice, _ properties: [AudioHardware.Address], directions: [AudioHardwareDirection] = [.output]) throws(HostError) -> [AudioHardware.Address] {
            let configuration = directions.flatMap { direction in streams.map { AudioHardware.Address($0, of: id, direction) } }
            let selected = try system.accessory(on: device, directions: directions) { properties } ?? []
            return (common + configuration + selected).filter(hardware.contains)
        }
        switch reading {
        case .process: return [kAudioProcessPropertyIsRunning, kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput].map(global).filter(hardware.contains)
        case .selection(let route):
            let eligibility = route == .soundEffects ? kAudioDevicePropertyDeviceCanBeDefaultSystemDevice : kAudioDevicePropertyDeviceCanBeDefaultDevice
            let identity = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyIsHidden, kAudioDevicePropertyDeviceUID, kAudioDevicePropertyDeviceHasChanged]
            let configuration = [kAudioDevicePropertyStreamConfiguration, eligibility].map { AudioHardware.Address($0, of: id, route.direction) }
            return [.devices] + (identity.map(global) + configuration).filter(hardware.contains)
        case .listening(let device): return try accessory(device, [kAudioDevicePropertyListeningMode, kAudioDevicePropertyListeningModeCapabilities].map(global))
        case .earPlacement(let device):
            return try accessory(
                device, [kAudioDevicePropertyInEarDetection, kAudioDevicePropertyPrimarySide, kAudioDevicePropertyInEarStatus].map(global), directions: AudioDevice.EarPlacement.directions)
        case .output:
            let metadata = [kAudioObjectPropertyName, kAudioObjectPropertyControlList, kAudioDevicePropertyDeviceHasChanged, kAudioDevicePropertyDeviceUID].map(global)
            let settings = (streams + layout).map { AudioHardware.Address($0, of: id, .output) }
            let main = try hardware.mainOutput(id)
            let levels = try main.contains(where: \.isVirtual) ? hardware.elements(of: id, .output) : []
            let channels = try levels.map { element throws(HostError) in try hardware.property(AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: id, .output, element: element))?.resolved }
            return try (metadata + settings).filter(hardware.contains) + main.map(\.resolved) + channels.compactMap(\.self) + hardware.dependencies(id, [.output])
        case .device:
            let directions: [AudioHardwareDirection] = [.output, .input]
            let identity = [kAudioObjectPropertyName, kAudioObjectPropertyControlList, kAudioDevicePropertyIsHidden, kAudioDevicePropertyModelUID].map(global)
            let selectors = streams + [kAudioDevicePropertyDeviceCanBeDefaultDevice] + layout
            let channels = try directions.map { direction throws(HostError) in
                let elements = try hardware.elements(of: id, direction)
                return selectors.map { AudioHardware.Address($0, of: id, direction) }
                    + elements.flatMap { element in
                        [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute, kAudioDevicePropertyVolumeRangeDecibels].map { AudioHardware.Address($0, of: id, direction, element: element) }
                    }
            }.flatMap(\.self)
            let main = [AudioHardware.Address(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, of: id, .output)]
            let addresses = try (common + identity + channels + main).map { address throws(HostError) in try hardware.property(address)?.resolved }
            return try addresses.compactMap(\.self) + hardware.dependencies(id, directions)
        }
    }

    @discardableResult func follow(_ claim: Claim, _ root: AudioHardware.Address, members: [AudioHardware.Address]? = nil) throws(HostError) -> Bool {
        try HostError.checkCancellation()
        try HostError.require(members == nil || claims[claim.id]?.addresses.isEmpty != true, .superseded(root.query))
        try claims[claim.id]?.cleanup.take()?.raise()
        let current = claims[claim.id]?.addresses ?? []
        let requested = [AudioHardware.Address.restarts, root] + (members ?? [])
        let required = members == nil ? current.union(requested) : Set(requested)
        let additions = required.subtracting(current)
        let retries = (claims.isEmpty ? Set(installed.keys) : additions).filter { installed[$0].map { $0.id == nil } == true }
        let failures = retries.compactMap { address in remove(address).flatMap { required.contains(address) ? $0 : nil } }
        try HostError(failures)?.raise()
        do throws(HostError) {
            try requested.lazy.filter({ self.installed[$0] == nil }).forEach { address throws(HostError) in
                let id = UUID()
                let remove = try address.query.readAudio { try hardware.listen(address, queue) { [weak self] in self?.signal(address, id) } }
                installed[address] = (id, 0, remove)
                signals.withLock { $0.install(address, id) }
            }
        } catch { throw error.adding([retire(additions)]) }
        claims[claim.id] = (required, claim.wake, nil)
        try retire(current.subtracting(required))?.raise()
        return !additions.isEmpty
    }

    private func remove(_ address: AudioHardware.Address) -> HostError? {
        let retired = installed[address]?.id
        installed[address]?.id = nil
        signals.withLock { state in state.restart = state.restart == retired ? nil : state.restart }
        return HostError.failure { () throws(HostError) in
            try address.query.readAudio { try installed[address]?.remove() }
            installed[address] = nil
        }
    }

    private func retire(_ keys: Set<AudioHardware.Address>) -> HostError? { HostError(keys.compactMap { key in claims.values.contains { $0.addresses.contains(key) } ? nil : remove(key) }) }

    private func release(_ id: UUID) -> HostError? {
        readers[id] = nil
        return claims.removeValue(forKey: id).flatMap { claim in HostError([claim.cleanup, retire(claim.addresses)]) }
    }

    private nonisolated func withdraw(_ id: UUID) { enqueue { _ = $0.release(id) } }

    private nonisolated func signal(_ address: AudioHardware.Address, _ id: UUID) {
        let delivery = signals.withLock { $0.record(address, id) ? queue : nil }
        delivery?.async { [weak self] in self?.assumeIsolated { owner in owner.deliver() } }
    }

    private func deliver() {
        let signals = self.signals.withLock { state in
            state.restart = state.restarting ? nil : state.restart
            return exchange(&state.pending, with: [:])
        }
        let changed = Set(
            signals.compactMap { id, report -> AudioHardware.Address? in
                switch installed[report.address]?.id {
                case id?:
                    installed[report.address]?.revision &+= report.count
                    return report.address
                default: return nil
                }
            })
        let affected = claims.filter { !$0.value.addresses.isDisjoint(with: changed) }
        let restarted = changed.contains(.restarts)
        let retired = restarted ? exchange(&installed, with: [:]) : [:]
        edits.withLock { $0 = restarted ? [:] : $0 }
        let failures = retired.compactMapKeyedValues { address, entry in HostError.failure { () throws(HostError) in try address.query.readAudio(entry.remove) } }
        claims = restarted ? claims.mapValues { record in ([], record.wake, HostError([record.cleanup] + record.addresses.map { failures[$0] })) } : claims
        let observations = affected.compactMap { id, claim -> UUID? in
            switch readers[id] {
            case nil:
                claim.wake.yield()
                return nil
            case .some: return id
            }
        }
        project(observations, discover: changed.contains(where: \.changesConfiguration))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioSystem {
    private enum Pending<Sample: Sendable>: Sendable {
        case unopened
        case opened(opening: Sample?, failure: Sample?, latest: Sample?)

        mutating func accept(_ sample: Sample, failed: Bool) {
            self =
                switch self {
                case .unopened: .opened(opening: sample, failure: nil, latest: nil)
                case .opened(let opening, _, _) where failed: .opened(opening: opening, failure: sample, latest: nil)
                case .opened(let opening, let failure, _): .opened(opening: opening, failure: failure, latest: sample)
                }
        }

        mutating func take() -> [Sample] {
            switch self {
            case .unopened: return []
            case .opened(let opening, let failure, let latest):
                self = .opened(opening: nil, failure: nil, latest: nil)
                return [opening, failure, latest].compactMap(\.self)
            }
        }
    }

    func observations<Value: Equatable & Sendable>(
        of root: AudioHardware.Address, reading: AudioListeners.Reading = .device, failed: @escaping @Sendable (Value) -> Bool = { _ in false },
        _ read: @escaping @Sendable (AudioSystem) throws(HostError) -> Value
    ) -> some AsyncSequence<Result<Value, HostError>, Never> & Sendable {
        PerIterator { [listeners] in
            let claim = AudioListeners.Claim(listeners, observing: true)
            let pending = Mutex(Pending<(generation: UInt64, result: Result<Value, HostError>)>.unopened)
            listeners.subscribe(claim, to: root, reading: reading, read) { generation, result in
                let isFailure = result.success.map(failed) ?? true
                pending.withLock { $0.accept((generation, result), failed: isFailure) }
            }
            return claim.wakes.flatMap { [claim] in
                defer { extendLifetime(claim) }
                return pending.withLock { $0.take() }.async
            }.removeDuplicates { previous, next in
                switch (previous.result, next.result) {
                case (.success(let left), .success(let right)): previous.generation == next.generation && left == right && !failed(left)
                default: false
                }
            }.map(\.result)
        }
    }
}
