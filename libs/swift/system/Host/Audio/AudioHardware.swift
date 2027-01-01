internal import AudioToolbox
internal import Concurrency
internal import CoreAudio
internal import Dispatch
public import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct AudioStatus: StatusCode {
    public static let errorDomain = NSOSStatusErrorDomain

    @Init(label: "_") public let code: Int32

    public var name: String { AudioHardwareError(code).errorDescription ?? String(code) }
}

struct AudioHardware: Sendable {
    struct Address: Hashable, Sendable {
        static let devices = Self(kAudioHardwarePropertyDevices)
        static let processes = Self(kAudioHardwarePropertyProcessObjectList)
        static let restarts = Self(kAudioHardwarePropertyServiceRestarted)

        let objectID: AudioObjectID
        let property: AudioObjectPropertyAddress

        init(
            _ selector: AudioObjectPropertySelector, of objectID: AudioObjectID = AudioObjectID(kAudioObjectSystemObject), _ direction: AudioHardwareDirection? = nil,
            element: UInt32 = kAudioObjectPropertyElementMain
        ) {
            let scope = direction.map { direction in direction == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput } ?? kAudioObjectPropertyScopeGlobal
            (self.objectID, property) = (objectID, PropertyAddress(selector, scope: scope, element: element))
        }

        var query: HostQuery { AudioDevice.Route.allCases.first { $0.address == self }.map(HostQuery.audioRoute) ?? (self == .processes ? .audioProcesses : .audioDevices) }

        fileprivate var object: AudioHardwareObject { AudioHardwareObject(id: objectID) }

        fileprivate var resolved: Self {
            get throws(any Error) {
                let kind: (id: AudioClassID, selector: AudioObjectPropertySelector)
                switch property.mSelector {
                case kAudioDevicePropertyVolumeScalar: kind = (kAudioVolumeControlClassID, kAudioLevelControlPropertyScalarValue)
                case kAudioDevicePropertyVolumeRangeDecibels: kind = (kAudioVolumeControlClassID, kAudioLevelControlPropertyDecibelRange)
                case kAudioDevicePropertyMute: kind = (kAudioMuteControlClassID, kAudioBooleanControlPropertyValue)
                default: return self
                }
                let controls: [AudioHardwareControl] = try object.hasProperty(address: property) ? [] : AudioHardwareDevice(id: objectID).controls
                let matching = try controls.filter { control in
                    try (control.classID == kind.id || control.baseClassID == kind.id) && control.scope == property.mScope && control.element == property.mElement
                }
                try HostError.require(matching.count <= 1, .unsupported(.audioDevices))
                return matching.first.map { control in Self(kind.selector, of: control.id) } ?? self
            }
        }
    }

    var contains: @Sendable (Address) -> Bool = { address in (try? address.resolved).map { target in target.object.hasProperty(address: target.property) } ?? false }
    var isSettable: @Sendable (Address) throws(any Error) -> Bool = { address in
        let target = try address.resolved
        return try target.object.isPropertySettable(address: target.property)
    }
    var read: @Sendable (Address) throws(any Error) -> Data = { address in
        let address = try address.resolved
        let object = address.object
        switch address {
        case AudioDevice.ListeningMode.address(on: address.objectID), AudioDevice.ListeningMode.capabilities(on: address.objectID):
            try HostError.require(object.classID != kAudioAggregateDeviceClassID, .unsupported(.audioDevices))
            try HostQuery.audioDevices.check(size: object.propertyDataSize(address: address.property), expected: MemoryLayout<UInt32>.size)
        default: break
        }
        return try object.propertyData(address: address.property)
    }

    var write: @Sendable (Address, Data) async throws(any Error) -> Data = { address, data in
        let address = try address.resolved
        switch address {
        case AudioDevice.ListeningMode.address(on: address.objectID):
            return try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) {
                try address.object.setPropertyData(address: address.property, data: data)
                return data
            }
        default:
            var data = data
            try await address.object.setPropertyData(address: address.property, data: &data)
            return data
        }
    }

    var resolveProperty: @Sendable (Address) throws(HostError) -> Address = { address throws(HostError) in try HostQuery.audioDevices.readAudio { try address.resolved } }

    var dependencies: @Sendable (AudioObjectID, [AudioHardwareDirection]) throws(HostError) -> [Address] = { id, directions throws(HostError) in
        try HostQuery.audioDevices.readAudio {
            let device = AudioHardwareDevice(id: id)
            let streams = try device.streams.filter { stream in try directions.contains(stream.direction) }
            let formats = streams.flatMap { stream in [kAudioStreamPropertyStartingChannel, kAudioStreamPropertyVirtualFormat].map { Address($0, of: stream.id) } }
            let controls = try device.controls.flatMap { control in [kAudioControlPropertyScope, kAudioControlPropertyElement].map { Address($0, of: control.id) } }
            return (formats + controls).filter { $0.object.hasProperty(address: $0.property) }
        }
    }

    var listen: @Sendable (Address, DispatchQueue, @escaping @Sendable () -> Void) throws(any Error) -> @Sendable () throws(any Error) -> Void = { address, queue, changed in
        let object = address.object
        object.delegates = [ChangeObserver(property: address.property, changed: changed)]
        try object.addListener(forProperties: [address.property], dispatchQueue: queue)
        return {
            try object.removeListener(forProperties: [address.property], dispatchQueue: queue)
            object.delegates = []
        }
    }

    var resolve: @Sendable (String) throws(HostError) -> AudioObjectID? = { uid throws(HostError) in try HostQuery.audioDevices.readAudio { try AudioHardwareSystem.shared.device(forUID: uid)?.id } }

    var identify: @Sendable (AudioObjectID) throws(HostError) -> (uid: String, name: String) = { objectID throws(HostError) in
        let device = AudioHardwareDevice(id: objectID)
        return try HostQuery.audioDevices.readAudio { try (device.uid, device.name) }
    }

    var channels: @Sendable (AudioObjectID, AudioHardwareDirection) throws(HostError) -> [UInt32] = { objectID, direction throws(HostError) in
        try HostQuery.audioDevices.readAudio {
            let device = AudioHardwareDevice(id: objectID)
            let streams = try device.streams.filter { stream in try stream.direction == direction }.flatMap { stream -> Range<UInt32> in
                let first = try HostError.require(UInt32(exactly: stream.startingChannel), or: .unsupported(.audioDevices))
                let end = try first.addingReportingOverflow(stream.virtualFormat.mChannelsPerFrame)
                try HostError.require(!end.overflow && first > 0, .unsupported(.audioDevices))
                return first..<end.partialValue
            }
            let scope = direction == .input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
            let controls = try device.controls.compactMap { control in try control.scope == scope ? control.element : nil }
            return Set(streams + controls).subtracting([kAudioObjectPropertyElementMain, kAudioObjectPropertyElementWildcard]).sorted()
        }
    }

    func elements(of objectID: AudioObjectID, _ direction: AudioHardwareDirection) throws(HostError) -> [UInt32] { try [kAudioObjectPropertyElementMain] + channels(objectID, direction) }

    var describe: @Sendable (AudioObjectID, Result<[AudioDevice.Control], HostError>) throws(HostError) -> AudioDevice = { objectID, controls throws(HostError) in
        try HostQuery.audioDevices.readAudio { try AudioDevice(objectID, controls: controls) }
    }

    var process: @Sendable (AudioObjectID) throws(HostError) -> AudioProcess = { objectID throws(HostError) in try HostQuery.audioProcesses.readAudio { try AudioProcess(objectID) } }
}

@safe actor AudioListeners {
    enum Reading: Equatable, Sendable {
        case device
        case output
        case listening(AudioObjectID)
        case process
    }

    final class Claim: Sendable {
        let wakes: AsyncStream<Void>
        fileprivate let wake: AsyncStream<Void>.Continuation
        fileprivate let id = UUID()
        private let owner: AudioListeners

        init(_ owner: AudioListeners, observing: Bool = false) {
            self.owner = owner
            (wakes, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            wake.onTermination = observing ? { @Sendable [id, weak owner] _ in owner?.withdraw(id) } : nil
        }

        deinit { owner.withdraw(id) }

        func close() async throws(HostError) { try await owner.release(id)?.raise() }
    }

    nonisolated let hardware: AudioHardware
    nonisolated let devices = AsyncLock(keyedBy: String.self)
    nonisolated let routes = AsyncLock(keyedBy: AudioDevice.Route.self)
    nonisolated let choices = Mutex<[AudioHardware.Address: Deferred<Void, Never>]>([:])
    nonisolated let edits = Mutex<[String: (owner: ObjectIdentifier, values: [AudioHardware.Address: AudioDevice.Change], claim: Claim)]>([:])
    private let queue = DispatchSerialQueue(label: String(reflecting: AudioListeners.self))
    private nonisolated let pending = Mutex<[UUID: (address: AudioHardware.Address, count: UInt64)]>([:])
    private var claims: [UUID: (addresses: Set<AudioHardware.Address>, wake: AsyncStream<Void>.Continuation)] = [:]
    private var installed: [AudioHardware.Address: (id: UUID?, revision: UInt64, remove: @Sendable () throws(any Error) -> Void)] = [:]
    private var generation = UUID()
    private var readers: [UUID: @Sendable (isolated AudioListeners, AudioSystem, Bool) -> Void] = [:]

    init(_ hardware: AudioHardware) { self.hardware = hardware }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    private var restarting: Bool { installed[.restarts]?.id.map { id in pending.withLock { $0[id] != nil } } ?? false }

    func require(_ claim: Claim, for query: HostQuery) throws(HostError) { try HostError.require(claims[claim.id] != nil && !restarting, .superseded(query)) }

    func revision(of address: AudioHardware.Address) -> UInt64? { installed[address].flatMap { entry in entry.id.map { id in entry.revision &+ pending.withLock { $0[id]?.count ?? 0 } } } }

    private nonisolated func enqueue(_ work: @escaping @Sendable (isolated AudioListeners) -> Void) { queue.async { [self] in assumeIsolated(work) } }

    nonisolated func subscribe<Value: Sendable>(
        _ claim: Claim, to root: AudioHardware.Address, reading: Reading, _ read: @escaping @Sendable (AudioSystem) throws(HostError) -> Value,
        publish: @escaping @Sendable (UUID, Result<Value, HostError>) -> Void
    ) {
        enqueue { [claim] owner in
            owner.readers[claim.id] = { [weak claim, opened = owner.generation] listeners, system, discover in
                claim.map { claim in
                    let outcome = Result { () throws(HostError) -> Value? in
                        let changed = try discover ? listeners.expand(claim, root, reading, opened, system) : false
                        let value = try changed ? nil : read(system)
                        try listeners.require(claim, for: root.query)
                        return value
                    }
                    switch outcome {
                    case .success(nil):
                        listeners.enqueue { [id = claim.id] in $0.project([id]) }
                        return
                    case .success(let value?): publish(listeners.generation, .success(value))
                    case .failure(let error): publish(listeners.generation, .failure(error))
                    }
                    claim.wake.yield()
                    (listeners.claims[claim.id] == nil ? claim.wake : nil)?.finish()
                }
            }
            owner.project([claim.id])
        }
    }

    private func expand(_ claim: Claim, _ root: AudioHardware.Address, _ reading: Reading, _ opened: UUID, _ system: AudioSystem) throws(HostError) -> Bool {
        switch reading {
        case .listening(let object):
            try HostError.require(opened == generation, .superseded(.audioDevices))
            return try observe(claim, root, objects: [object], reading: reading)
        default:
            try follow(claim, root)
            return try observe(claim, root, objects: system.objects(at: root).filter { $0 != kAudioObjectUnknown }, reading: reading)
        }
    }

    private func project(_ ids: [UUID], discover: Bool = true) {
        func shared<Key: Hashable & Sendable, Value: Sendable, Failure: Error>(_ read: @escaping @Sendable (Key) throws(Failure) -> Value) -> @Sendable (Key) throws(Failure) -> Value {
            let values = Mutex<[Key: Result<Value, Failure>]>([:])
            return { key throws(Failure) in
                switch values.withLock({ $0[key] }) {
                case let cached?: return try cached.get()
                case nil:
                    let result = Result { () throws(Failure) in try read(key) }
                    values.withLock { $0[key] = result }
                    return try result.get()
                }
            }
        }
        var source = hardware
        source.contains = shared(hardware.contains)
        source.read = shared(hardware.read)
        source.identify = shared(hardware.identify)
        source.process = shared(hardware.process)
        source.isSettable = shared(hardware.isSettable)
        let system = AudioSystem(source, listeners: self)
        ids.forEach { readers[$0]?(self, system, discover) }
    }

    func observe(_ claim: Claim, _ root: AudioHardware.Address, objects: [AudioObjectID], reading: Reading) throws(HostError) -> Bool {
        let members = try objects.map { id throws(HostError) in try properties(of: id, for: reading) }.flatMap(\.self)
        return try follow(claim, root, members: members)
    }

    private func properties(of id: AudioObjectID, for reading: Reading) throws(HostError) -> [AudioHardware.Address] {
        let common = [
            kAudioObjectPropertyName, kAudioObjectPropertyControlList, kAudioDevicePropertyDeviceUID, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceHasChanged,
            kAudioDevicePropertyTransportType
        ].map { AudioHardware.Address($0, of: id) }
        switch reading {
        case .process: return [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput].map { AudioHardware.Address($0, of: id) }.filter(hardware.contains)
        case .listening:
            return
                (common + [
                    .devices, AudioHardware.Address(kAudioDevicePropertyStreamConfiguration, of: id, .output), AudioDevice.ListeningMode.address(on: id), AudioDevice.ListeningMode.capabilities(on: id)
                ]).filter(hardware.contains)
        case .output, .device:
            let directions: [AudioHardwareDirection] = reading == .output ? [.output] : [.output, .input]
            let identity = [kAudioDevicePropertyIsHidden, kAudioDevicePropertyModelUID].map { AudioHardware.Address($0, of: id) }
            let selectors = [
                kAudioDevicePropertyStreams, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyPreferredChannelLayout,
                kAudioDevicePropertyPreferredChannelsForStereo
            ]
            let channels = try directions.map { direction throws(HostError) in
                let elements = try hardware.elements(of: id, direction)
                return selectors.map { AudioHardware.Address($0, of: id, direction) }
                    + elements.flatMap { element in
                        [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute, kAudioDevicePropertyVolumeRangeDecibels].map { AudioHardware.Address($0, of: id, direction, element: element) }
                    }
            }.flatMap(\.self)
            let main = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice].map { AudioHardware.Address($0, of: id, .output) }
            return try (common + identity + channels + main).filter(hardware.contains) + hardware.dependencies(id, directions)
        }
    }

    @discardableResult func follow(_ claim: Claim, _ root: AudioHardware.Address, members: [AudioHardware.Address]? = nil) throws(HostError) -> Bool {
        try HostError.checkCancellation()
        let current = claims[claim.id]?.addresses ?? []
        let requested = try [AudioHardware.Address.restarts, root] + (members?.map(hardware.resolveProperty) ?? [])
        let required = members == nil ? current.union(requested) : Set(requested)
        switch required {
        case current: return false
        default: break
        }
        let additions = required.subtracting(current)
        let retries = (claims.isEmpty ? Set(installed.keys) : additions).filter { installed[$0].map { $0.id == nil } == true }
        let failures = retries.compactMap { address in remove(address).flatMap { required.contains(address) ? $0 : nil } }
        try HostError(failures)?.raise()
        do throws(HostError) {
            try requested.lazy.filter({ self.installed[$0] == nil }).forEach { address throws(HostError) in
                let id = UUID()
                let remove = try address.query.readAudio { try hardware.listen(address, queue) { [weak self] in self?.signal(address, id) } }
                installed[address] = (id, 0, remove)
            }
        } catch { throw error.adding([retire(additions)]) }
        claims[claim.id] = (required, claim.wake)
        try retire(current.subtracting(required))?.raise()
        return !additions.isEmpty
    }

    private func remove(_ address: AudioHardware.Address) -> HostError? {
        installed[address]?.id = nil
        return HostError.failure { () throws(HostError) in
            try address.query.readAudio { try installed[address]?.remove() }
            installed[address] = nil
        }
    }

    private func retire(_ keys: Set<AudioHardware.Address>) -> HostError? { HostError(keys.compactMap { key in claims.values.contains { $0.addresses.contains(key) } ? nil : remove(key) }) }

    private func release(_ id: UUID) -> HostError? {
        readers[id] = nil
        return claims.removeValue(forKey: id).flatMap { claim in
            claim.wake.finish()
            return retire(claim.addresses)
        }
    }

    private nonisolated func withdraw(_ id: UUID) { enqueue { _ = $0.release(id) } }

    private nonisolated func signal(_ address: AudioHardware.Address, _ id: UUID) {
        let delivery = pending.withLock { signals in
            let queue = signals.isEmpty ? self.queue : nil
            signals[id] = (address, (signals[id]?.count ?? 0) &+ 1)
            return queue
        }
        delivery?.async { [weak self] in self?.assumeIsolated { owner in owner.deliver() } }
    }

    private func deliver() {
        let signals = pending.withLock { exchange(&$0, with: [:]) }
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
        switch installed[.restarts]?.id.flatMap({ signals[$0] }) {
        case .some:
            generation = UUID()
            claims.removeAll()
            let retired = exchange(&installed, with: [:])
            retired.values.forEach { _ = try? $0.remove() }
        case nil: break
        }
        let observations = affected.compactMap { id, claim -> UUID? in
            switch readers[id] {
            case nil:
                claim.wake.yield()
                return nil
            case .some: return id
            }
        }
        let discover =
            !observations.isEmpty
            && changed.contains { address in
                switch address.property.mSelector {
                case kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute, kAudioLevelControlPropertyScalarValue,
                    kAudioBooleanControlPropertyValue, kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput:
                    false
                default: true
                }
            }
        switch observations {
        case []: break
        default: project(observations, discover: discover)
        }
    }
}

@MemberwiseInit(.fileprivate) private struct ChangeObserver: PropertyListenerDelegate, Sendable {
    fileprivate let property: AudioObjectPropertyAddress
    fileprivate let changed: @Sendable () -> Void

    func propertiesChanged(properties: [AudioObjectPropertyAddress]) { properties.firstIndex(of: property).map { _ in changed() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioDevice.ListeningMode {
    static func address(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x6C73_746D, of: objectID) }
    static func capabilities(on objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(0x6C73_6D73, of: objectID) }
}

extension HostQuery {
    func readAudio<Value>(_ body: () throws(any Error) -> Value) throws(HostError) -> Value { do { return try body() } catch { throw refusal(error) } }
    func writeAudio<Value>(_ body: () async throws(any Error) -> Value) async throws(HostError) -> Value { do { return try await body() } catch { throw refusal(error) } }

    func word<Value: ConvertibleFromBytes>(_ data: Data, as _: Value.Type = Value.self) throws(HostError) -> Value {
        try check(size: data.count, expected: MemoryLayout<Value>.size)
        return data.bytes.load(fromByteOffset: 0, as: Value.self)
    }

    private func refusal(_ error: any Error) -> HostError {
        switch error {
        case let failure as HostError: failure
        case is CancellationError: .cancelled
        default: .audio(self, AudioStatus((error as? AudioHardwareError)?.error ?? kAudioHardwareUnspecifiedError))
        }
    }
}
