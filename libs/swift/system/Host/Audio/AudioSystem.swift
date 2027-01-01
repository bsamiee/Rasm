internal import AsyncAlgorithms
internal import AudioToolbox
internal import CasePathsCore
internal import Concurrency
internal import CoreAudio
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct AudioSystem: Sendable {
    struct Target: Sendable {
        let uid: String
        let objectID: AudioObjectID
        var route: AudioDevice.Route?

        var query: HostQuery { route.map(HostQuery.audioRoute) ?? .audioDevices }

        func query(_ address: AudioHardware.Address) -> HostQuery { .audioProperty(uid: uid, objectID: objectID, address: address.property) }
    }

    enum Scope: Sendable {
        case device(Target)
        case route(AudioDevice.Route)
    }

    static let shared = AudioSystem(AudioHardware())

    private let hardware: AudioHardware
    let listeners: AudioListeners

    init(_ hardware: AudioHardware, listeners: AudioListeners? = nil) { (self.hardware, self.listeners) = (hardware, listeners ?? AudioListeners(hardware)) }

    // --- [READINGS]

    func reading<Word: ConvertibleFromBytes, Value>(_ address: AudioHardware.Address, of target: Target, _ decode: (Word, HostQuery) throws(HostError) -> Value) -> Result<Value, HostError>? {
        let query = target.query(address)
        return hardware.contains(address) ? Result { () throws(HostError) in try decode(word(at: address, query), query) } : nil
    }

    private static func muted(_ word: UInt32, _ query: HostQuery) throws(HostError) -> Bool { try HostError.require(word <= 1 ? word != 0 : nil, or: .unrecognized(query, String(word))) }
    private static func level(_ level: Float, _ query: HostQuery) throws(HostError) -> Float { try HostError.require((0...1).contains(level) ? level : nil, or: .outOfRange(query, Double(level))) }

    func isSettable(_ address: AudioHardware.Address, of target: Target) -> Result<Bool, HostError>? {
        hardware.contains(address) ? Result { () throws(HostError) in try target.query(address).readAudio { try hardware.isSettable(address) } } : nil
    }

    func allDevices() throws(HostError) -> [AudioDevice] {
        let devices = try members(of: .devices, device)
        try HostError.require(Set(devices.map(\.uid)).count == devices.count, .unsupported(.audioDevices))
        return devices.sorted { left, right in left.uid < right.uid }
    }
    func current(_ route: AudioDevice.Route) throws(HostError) -> AudioDevice? { try defaultDevice(of: route).map(device) }

    func processes() throws(HostError) -> [AudioProcess] { try members(of: .processes, hardware.process).sorted { left, right in left.id < right.id } }

    private func word<Word: ConvertibleFromBytes>(at address: AudioHardware.Address, _ query: HostQuery) throws(HostError) -> Word { try query.word(query.readAudio { try hardware.read(address) }) }

    func objects(at address: AudioHardware.Address, fresh: Bool = false) throws(HostError) -> [AudioObjectID] {
        let query = address.query
        let source = fresh ? listeners.hardware : hardware
        let data = try query.readAudio { try source.read(address) }
        try HostError.require(data.count.isMultiple(of: MemoryLayout<AudioObjectID>.stride), .unsupported(query))
        return stride(from: 0, to: data.count, by: MemoryLayout<AudioObjectID>.stride).map { offset in data.bytes.load(fromByteOffset: offset, as: AudioObjectID.self) }
    }

    private func members<Member>(of list: AudioHardware.Address, _ read: (AudioObjectID) throws(HostError) -> Member) throws(HostError) -> [Member] {
        try objects(at: list).map { objectID throws(HostError) -> Member? in
            do throws(HostError) { return try read(objectID) } catch {
                try HostError.require(error == .audio(list.query, AudioStatus(kAudioHardwareBadObjectError)), error)
                try HostError.require(!objects(at: list, fresh: true).contains(objectID), error)
                return nil
            }
        }.compactMap(\.self)
    }

    private func defaultDevice(of route: AudioDevice.Route) throws(HostError) -> AudioObjectID? { try objects(at: route.address).first { $0 != kAudioObjectUnknown } }

    private func device(_ objectID: AudioObjectID) throws(HostError) -> AudioDevice {
        let target = try Target(uid: hardware.identify(objectID).uid, objectID: objectID)
        try HostError.require(!target.uid.isEmpty, .absent(.audioDevices))
        return try describe(target, controls: Result { () throws(HostError) in try controls(of: target, .output) + controls(of: target, .input) })
    }

    func describe(_ target: Target, controls: Result<[AudioDevice.Control], HostError>) throws(HostError) -> AudioDevice {
        let device = try hardware.describe(target.objectID, controls)
        return try HostError.require(device.uid == target.uid ? device : nil, or: .superseded(.audioDevices))
    }

    private func controls(of target: Target, _ direction: AudioHardwareDirection) throws(HostError) -> [AudioDevice.Control] {
        try hardware.elements(of: target.objectID, direction).compactMap { element in
            let control = control(of: target, direction, element)
            return control.volume != nil || control.isMuted != nil ? control : nil
        }
    }

    private func control(of target: Target, _ direction: AudioHardwareDirection, _ element: UInt32) -> AudioDevice.Control {
        func at(_ selector: AudioObjectPropertySelector) -> AudioHardware.Address { AudioHardware.Address(selector, of: target.objectID, direction, element: element) }
        let (volume, mute) = (at(kAudioDevicePropertyVolumeScalar), at(kAudioDevicePropertyMute))
        return AudioDevice.Control(
            direction: direction, element: element, volume: reading(volume, of: target, Self.level),
            volumeDecibelRange: reading(at(kAudioDevicePropertyVolumeRangeDecibels), of: target) { (bounds: SIMD2<Double>, query) throws(HostError) -> ClosedRange<Double> in
                try HostError.require(bounds.x.isFinite && bounds.y.isFinite && bounds.x <= bounds.y ? bounds.x...bounds.y : nil, or: .outOfRange(query, bounds.x))
            }, isMuted: reading(mute, of: target, Self.muted), canSetVolume: isSettable(volume, of: target), canSetMute: isSettable(mute, of: target))
    }

    // --- [OBSERVATION]

    private struct Pending<Sample: Sendable>: Sendable {
        private var opened = false
        private var opening: Sample?
        private var failure: Sample?
        private var latest: Sample?

        mutating func accept(_ sample: Sample, failed: Bool) {
            switch (opened, failed) {
            case (false, _): (opened, opening) = (true, sample)
            case (true, false): latest = sample
            case (true, true): (failure, latest) = (sample, nil)
            }
        }

        mutating func take() -> [Sample] { [opening.take(), failure.take(), latest.take()].compactMap(\.self) }
    }

    func observations<Value: Equatable & Sendable>(
        of root: AudioHardware.Address, reading: AudioListeners.Reading = .device, failed: @escaping @Sendable (Value) -> Bool = { _ in false },
        _ read: @escaping @Sendable (AudioSystem) throws(HostError) -> Value
    ) -> some AsyncSequence<Result<Value, HostError>, Never> & Sendable {
        PerIterator { [listeners] in
            let claim = AudioListeners.Claim(listeners, observing: true)
            let pending = Mutex(Pending<(generation: UUID, result: Result<Value, HostError>)>())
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

    // --- [ADMISSION]

    func admit(_ target: Target) throws(HostError) {
        let query = target.query
        let current = if let route = target.route { try defaultDevice(of: route) } else { try hardware.resolve(target.uid) }
        try HostError.require(query.require(current) == target.objectID, .superseded(query))
        try HostError.require(hardware.identify(target.objectID).uid == target.uid, .superseded(query))
    }

    private func exclusively<Value>(_ scope: Scope, _ work: (Target) async throws(HostError) -> Value) async throws(HostError) -> Value {
        switch scope {
        case .device(let target):
            try await listeners.devices.withLock(for: target.uid) { () async throws(HostError) in
                try admit(target)
                return try await work(target)
            }
        case .route(let route):
            try await listeners.routes.withLock(for: route) { () async throws(HostError) in
                let objectID = try HostQuery.audioRoute(route).require(defaultDevice(of: route))
                return try await exclusively(.device(Target(uid: hardware.identify(objectID).uid, objectID: objectID, route: route)), work)
            }
        }
    }

    // --- [WRITES]

    @concurrent func set(
        _ change: AudioDevice.Change, _ direction: AudioHardwareDirection, _ element: UInt32 = kAudioObjectPropertyElementMain, on scope: Scope
    ) async throws(HostError) -> AudioDevice.Change {
        try HostError.require(element != kAudioObjectPropertyElementWildcard, .unsupported(.audioDevices))
        return try await exclusively(scope) { target async throws(HostError) in
            let selector = change.is(\.volume) ? kAudioDevicePropertyVolumeScalar : kAudioDevicePropertyMute
            return try await submit([(AudioHardware.Address(selector, of: target.objectID, direction, element: element), change)], to: target) { applied in applied[0] }
        }
    }

    private func write(_ change: AudioDevice.Change, to address: AudioHardware.Address, _ query: HostQuery) async throws(HostError) -> AudioDevice.Change {
        let data = RawSpan(bytesOf: change.word).withUnsafeBytes { bytes in unsafe Data(bytes) }
        let word: UInt32 = try query.word(await query.writeAudio { () async throws(any Error) in try await hardware.write(address, data) })
        return try HostError.require(change.reading(word).flatMap { answer in answer == change || change.is(\.volume) ? answer : nil }, or: .readBack(query, UInt64(word)))
    }

    private func readBack(_ change: AudioDevice.Change, at address: AudioHardware.Address, on target: Target) -> Result<AudioDevice.Change, HostError> {
        Result { () throws(HostError) in
            try admit(target)
            let query = target.query(address)
            let word: UInt32 = try word(at: address, query)
            return try HostError.require(change.reading(word), or: .unrecognized(query, String(word)))
        }
    }

    private func submit<Value>(
        _ changes: [(address: AudioHardware.Address, change: AudioDevice.Change)], to target: Target, during edit: AudioOutput.Edit? = nil, _ settled: ([AudioDevice.Change]) throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try changes.forEach { address, _ throws(HostError) in try HostError.require(isSettable(address, of: target)?.get() == true, .unsupported(target.query(address))) }
        let claim = AudioListeners.Claim(listeners)
        try await listeners.follow(claim, target.route?.address ?? .devices, members: changes.map(\.address))
        return try await HostError.withCleanup { () async throws(HostError) in
            try HostError.checkCancellation()
            try admit(target)
            let replaces = edit == nil && changes.contains { $0.address.property.mScope == kAudioObjectPropertyScopeOutput }
            let previous = listeners.edits.withLock { replaces ? $0.removeValue(forKey: target.uid) : nil }
            try await previous?.claim.close()
            var applied: [AudioDevice.Change] = []
            do throws(HostError) {
                try await changes.async.forEach { address, change async throws(HostError) in
                    let query = target.query(address)
                    try await listeners.require(claim, for: query)
                    try HostError.checkCancellation()
                    try admit(target)
                    let result = await Result { () async throws(HostError) in try await write(change, to: address, query) }
                    let confirmed = try result.mapError { cause in HostError.unconfirmedAudio(property: query, attempted: change, readBack: readBack(change, at: address, on: target), cause: cause) }
                        .get()
                    applied.append(confirmed)
                    try edit.map { edit throws(HostError) in
                        let gains = try address.property.mSelector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume ? values(of: target).filter { $0.value.is(\.volume) } : [address: confirmed]
                        listeners.edits.withLock { $0[edit.target.uid]?.values.merge(gains) { _, updated in updated } }
                    }
                }
                try await listeners.require(claim, for: target.query)
                try admit(target)
                try HostError.checkCancellation()
                return try settled(applied)
            } catch { throw applied.isEmpty ? error : .partialAudio(uid: target.uid, applied: applied, cause: error) }
        } cleanup: { () async throws(HostError) in
            try await claim.close()
        }
    }

    // --- [OUTPUTS]

    func output(_ objectID: AudioObjectID) throws(HostError) -> AudioOutput {
        let (uid, name) = try hardware.identify(objectID)
        try HostError.require(!uid.isEmpty, .absent(.audioDevices))
        let target = Target(uid: uid, objectID: objectID)
        return try AudioOutput(
            id: objectID, uid: uid, name: name, volume: reading(volume(of: objectID), of: target, Self.level)?.get(), isMuted: reading(mute(of: objectID), of: target, Self.muted)?.get())
    }

    func output(uid: String) throws(HostError) -> AudioOutput {
        let objectID = try HostQuery.audioDevices.require(hardware.resolve(uid))
        let device = try device(objectID)
        try HostError.require(device.uid == uid, .superseded(.audioOutput))
        try HostError.require(device.channelCount(in: .output).get() > 0 && device.isAlive, .unsupported(.audioOutput))
        return try output(objectID)
    }

    func defaultOutput() throws(HostError) -> AudioOutput? { try defaultDevice(of: .output).map(output) }

    func outputChanges() -> some AsyncSequence<Result<AudioOutput?, HostError>, Never> & Sendable {
        observations(of: AudioDevice.Route.output.address, reading: .output) { system throws(HostError) in try system.defaultOutput() }
    }

    @discardableResult @concurrent func apply(_ request: AudioOutput.Request, to scope: Scope = .route(.output)) async throws(HostError) -> AudioOutput {
        try await exclusively(scope) { target async throws(HostError) in try await apply(request, to: target) }
    }

    private func mute(of objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(kAudioDevicePropertyMute, of: objectID, .output) }

    private func volume(of objectID: AudioObjectID) -> AudioHardware.Address {
        let main = AudioHardware.Address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, of: objectID, .output)
        return hardware.contains(main) ? main : AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: objectID, .output)
    }

    private func apply(_ request: AudioOutput.Request, to target: Target, during edit: AudioOutput.Edit? = nil) async throws(HostError) -> AudioOutput {
        let current = try output(target.objectID)
        let requested = try current.adjusted(by: request)
        let (volumeAddress, muteAddress) = (volume(of: target.objectID), mute(of: target.objectID))
        let level = requested.volume == current.volume ? nil : requested.volume.map { volume in (address: volumeAddress, change: AudioDevice.Change.volume(volume)) }
        let muted = requested.isMuted == current.isMuted ? nil : requested.isMuted.map { isMuted in (address: muteAddress, change: AudioDevice.Change.muted(isMuted)) }
        let changes = [level, muted].compactMap(\.self)
        return try await changes.isEmpty ? current : submit(changes, to: target, during: edit) { _ throws(HostError) in try output(target.objectID) }
    }

    // --- [EDITS]

    @concurrent func beginEdit(on output: AudioOutput) async throws(HostError) -> AudioOutput.Edit {
        let target = output.target
        return try await exclusively(.device(target)) { _ async throws(HostError) in
            let claim = AudioListeners.Claim(listeners)
            do throws(HostError) {
                _ = try await listeners.observe(claim, .devices, objects: [target.objectID], reading: .output)
                try admit(target)
                let values = try values(of: target)
                try HostError.require(!values.isEmpty, .unsupported(.audioOutput))
                let edit = try AudioOutput.Edit(original: self.output(target.objectID), values: values, system: self)
                let previous = listeners.edits.withLock { $0.removeValue(forKey: target.uid) }
                try await previous?.claim.close()
                try await listeners.require(claim, for: .audioOutput)
                listeners.edits.withLock { $0[target.uid] = (ObjectIdentifier(edit), values, claim) }
                return edit
            } catch { throw error.adding([await HostError.failure { () async throws(HostError) in try await claim.close() }]) }
        }
    }

    @concurrent func apply(_ request: AudioOutput.Request, during edit: AudioOutput.Edit) async throws(HostError) -> AudioOutput {
        try await during(edit) { _ async throws(HostError) in try await apply(request, to: edit.target, during: edit) }
    }

    @concurrent func commit(_ edit: AudioOutput.Edit) async throws(HostError) {
        try await withTaskCancellationShield { () async throws(HostError) in
            try await listeners.devices.withLock(for: edit.target.uid) { () async throws(HostError) in
                let claim = try HostError.require(close(edit), or: .superseded(.audioOutput))
                try await claim.close()
            }
        }
    }

    @concurrent func restore(_ edit: AudioOutput.Edit) async throws(HostError) {
        try await HostError.withCleanup { () async throws(HostError) in
            try await withTaskCancellationShield { () async throws(HostError) in
                try await during(edit) { current async throws(HostError) in
                    let isMuteFirst = edit.original.isMuted == true
                    let changes = edit.values.filter { address, change in current[address] != change }.map { address, change in (address: address, change: change) }
                    let ordered = changes.sorted { left, right in left.change.is(\.muted) == isMuteFirst && right.change.is(\.muted) != isMuteFirst }
                    try await submit(ordered, to: edit.target, during: edit) { _ throws(HostError) in
                        let settled = try values(of: edit.target)
                        let missed = edit.values.first { address, change in settled[address] != change }
                        try missed.map { address, _ in HostError.readBack(edit.target.query(address), UInt64(settled[address]?.word ?? 0)) }?.raise()
                    }
                }
            }
        } cleanup: { () async throws(HostError) in
            try await close(edit)?.close()
        }
    }

    @discardableResult func close(_ edit: AudioOutput.Edit) -> AudioListeners.Claim? {
        listeners.edits.withLock { edits in edits[edit.target.uid]?.owner == ObjectIdentifier(edit) ? edits.removeValue(forKey: edit.target.uid)?.claim : nil }
    }

    private func values(of target: Target) throws(HostError) -> [AudioHardware.Address: AudioDevice.Change] {
        let volumes = try hardware.elements(of: target.objectID, .output).map { AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: target.objectID, .output, element: $0) }
        let gains = Set(volumes + [volume(of: target.objectID)]).compactMap { address in reading(address, of: target, Self.level).map { (address, $0.map(AudioDevice.Change.volume)) } }
        let mute = mute(of: target.objectID)
        let muted = reading(mute, of: target, Self.muted).map { (mute, $0.map(AudioDevice.Change.muted)) }
        return try Dictionary(uniqueKeysWithValues: gains + [muted].compactMap(\.self)).mapValues { value throws(HostError) in try value.get() }
    }

    private func during<Value>(_ edit: AudioOutput.Edit, _ work: ([AudioHardware.Address: AudioDevice.Change]) async throws(HostError) -> Value) async throws(HostError) -> Value {
        try await exclusively(.device(edit.target)) { _ async throws(HostError) in
            let active = try HostError.require(listeners.edits.withLock { $0[edit.target.uid] }, or: .superseded(.audioOutput))
            try await listeners.require(active.claim, for: .audioOutput)
            let current = try values(of: edit.target)
            try HostError.require(active.owner == ObjectIdentifier(edit) && active.values == current, .superseded(.audioOutput))
            return try await work(current)
        }
    }

    // --- [CHOICES]

    func select<C: Clock<Duration>>(_ uid: String, for route: AudioDevice.Route, until deadline: C.Instant, clock: C) async throws(HostError) -> AudioDevice {
        let query = HostQuery.audioRoute(route)
        try HostError.require(!uid.isEmpty, .absent(query))
        let last = Mutex<Result<String?, HostError>?>(nil)
        @Sendable func current() -> Result<String?, HostError> {
            let reading = Result { () throws(HostError) in try defaultDevice(of: route).map { object throws(HostError) in try hardware.identify(object).uid } }
            last.withLock { $0 = reading }
            return reading
        }
        return try await choosing(route.address, query, until: deadline, clock: clock) { submitted, error in
            .selection(route: route, uid: uid, submitted: submitted != nil, last: last.withLock(\.self), cause: error)
        } work: { [self] claim, send async throws(HostError) in
            try await listeners.follow(claim, route.address, members: [.devices])
            let arrival = await claim.wakes.readings { [self] in
                await Result { () async throws(HostError) in
                    try await listeners.require(claim, for: query)
                    return try hardware.resolve(uid)
                }
            }.first { $0 != .success(nil) }
            let target = try HostQuery.audioDevices.require(HostError.require(arrival, or: .cancelled).get())
            let eligibility = route == .soundEffects ? kAudioDevicePropertyDeviceCanBeDefaultSystemDevice : kAudioDevicePropertyDeviceCanBeDefaultDevice
            let properties = [
                AudioHardware.Address(kAudioDevicePropertyDeviceIsAlive, of: target), AudioHardware.Address(kAudioDevicePropertyIsHidden, of: target),
                AudioHardware.Address(kAudioDevicePropertyDeviceUID, of: target), AudioHardware.Address(kAudioDevicePropertyStreamConfiguration, of: target, route.direction),
                AudioHardware.Address(eligibility, of: target, route.direction)
            ]
            try await listeners.require(claim, for: query)
            try await listeners.follow(claim, route.address, members: [.devices] + properties.filter(hardware.contains))
            return try await listeners.routes.withLock(for: route) { () async throws(HostError) in
                @Sendable func candidate() throws(HostError) -> AudioDevice {
                    try HostError.require(HostQuery.audioDevices.require(hardware.resolve(uid)) == target, .superseded(query))
                    let candidate = try device(target)
                    try HostError.require(candidate.uid == uid, .superseded(query))
                    try HostError.require(candidate.canBeDefault(for: route).get(), .unsupported(query))
                    return candidate
                }
                try await listeners.require(claim, for: query)
                let initial = try candidate()
                let original = try current().get()
                switch original {
                case uid?: return initial
                default: break
                }
                let sent = await Result { () async throws(HostError) in try await send(.defaultDevice(target)) }
                let replies = chain([current()].async, claim.wakes.map { _ in current() })
                try sent.get()
                let selected = await replies.compactMap { [self] reply -> Result<AudioDevice, HostError>? in
                    do throws(HostError) {
                        try await listeners.require(claim, for: query)
                        let current = try reply.get()
                        try HostError.require(current == nil || current == original || current == uid, .superseded(query))
                        let live = try candidate()
                        return current == uid ? .success(live) : nil
                    } catch { return .failure(error) }
                }.first { _ in true }
                return try HostError.require(selected, or: .cancelled).get()
            }
        }
    }

    func setListeningMode<C: Clock<Duration>>(
        _ mode: AudioDevice.ListeningMode, on device: AudioDevice, confirmingFor interval: Duration, until deadline: C.Instant, clock: C
    ) async throws(HostError) -> (previous: AudioDevice.ListeningMode, current: AudioDevice.ListeningMode) {
        let address = AudioDevice.ListeningMode.address(on: device.objectID)
        let query = device.target.query(address)
        let requested = AudioDevice.Change.listeningMode(mode)
        @Sendable func reading() -> Result<AudioDevice.Change, HostError> { readBack(requested, at: address, on: device.target) }
        try HostError.require(interval > .zero, .outOfRange(query, interval / .seconds(1)))
        return try await choosing(address, query, until: deadline, clock: clock) { submitted, error in
            submitted.map { .unconfirmedAudio(property: query, attempted: $0, readBack: reading(), cause: error) } ?? error
        } work: { [self] claim, send async throws(HostError) in
            _ = try await listeners.observe(claim, address, objects: [device.objectID], reading: .listening(device.objectID))
            return try await exclusively(.device(device.target)) { _ async throws(HostError) in
                let listening = try HostError.require(listening(on: device), or: .unsupported(query))
                let previous = try HostError.require(listening.current, or: .unsupported(query)).get()
                switch previous {
                case mode: return (previous, mode)
                default: break
                }
                try HostError.require(listening.requestableModes.contains(mode), .unsupported(query))
                try HostError.require(clock.now.advanced(by: interval) < deadline, .timedOut(query))
                let baseline = try HostError.require(await listeners.revision(of: address), or: .superseded(query))
                try await send(requested)
                let confirmed = await claim.wakes.contains { _ in
                    let revision = await listeners.revision(of: address)
                    return revision == nil || (revision != baseline && reading() != .success(.listeningMode(previous)))
                }
                try HostError.require(confirmed, .cancelled)
                try await listeners.require(claim, for: query)
                try HostError.require(reading().get() == requested, .superseded(query))
                let disturbed = await Task.withDeadline(in: interval, clock: clock) { await claim.wakes.contains { _ in reading() != .success(requested) } }
                try HostError.checkCancellation()
                try await listeners.require(claim, for: query)
                let settled = try HostError.require(self.listening(on: device), or: .superseded(query))
                try HostError.require(settled.current?.get() == mode && disturbed == nil, .superseded(query))
                try HostError.require(settled.capabilities?.get().advertised.contains(mode) == true, .superseded(query))
                return (previous, mode)
            }
        }
    }

    private func choosing<Value: Sendable, C: Clock<Duration>>(
        _ address: AudioHardware.Address, _ query: HostQuery, until deadline: C.Instant, clock: C, failure: (AudioDevice.Change?, HostError) -> HostError,
        work: @escaping @Sendable (AudioListeners.Claim, _ send: @escaping @Sendable (AudioDevice.Change) async throws(HostError) -> Void) async throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try HostError.checkCancellation()
        try HostError.require(clock.now < deadline, .timedOut(query))
        let replaced = Deferred<Void, Never>()
        listeners.choices.withLock { exchange(&$0[address], with: replaced) }?.resolve()
        let claim = AudioListeners.Claim(listeners)
        let submission = Mutex<(change: AudioDevice.Change, refusal: HostError?)?>(nil)
        let send: @Sendable (AudioDevice.Change) async throws(HostError) -> Void = { [self] requested async throws(HostError) in
            try await listeners.require(claim, for: query)
            try HostError.checkCancellation()
            try HostError.require(clock.now < deadline, .timedOut(query))
            try submission.withLock { held throws(HostError) in
                try HostError.require(held == nil && listeners.choices.withLock { $0[address] === replaced }, .superseded(query))
                held = (requested, nil)
            }
            do throws(HostError) { _ = try await write(requested, to: address, query) } catch {
                submission.withLock { $0?.refusal = error }
                throw error
            }
        }
        let outcome = await Result { () async throws(HostError) in
            let value = try await Task.withDeadline(at: deadline, clock: clock) { () async throws(HostError) in
                try await Task.race({ () async throws(HostError) in try await work(claim, send) }, against: { await replaced.outcome().map { _ in .failure(.superseded(query)) } })
            }
            try HostError.checkCancellation()
            return try HostError.require(value, or: .timedOut(query))
        }
        let retired = listeners.choices.withLock { choices in choices[address] === replaced ? choices.removeValue(forKey: address) : nil }
        let cleanup = await withTaskCancellationShield { await HostError.failure { () async throws(HostError) in try await claim.close() } }
        let submitted = submission.withLock(\.self)
        let cause = submitted?.refusal
        let error = retired == nil ? HostError.superseded(query) : outcome.failure
        try HostError([cause, error == cause ? nil : error, cleanup]).map { failure(submitted?.change, $0) }?.raise()
        return try outcome.get()
    }
}
