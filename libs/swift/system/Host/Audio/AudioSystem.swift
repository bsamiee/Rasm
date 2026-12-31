internal import AsyncAlgorithms
internal import AudioToolbox
internal import CasePathsCore
internal import Concurrency
internal import CoreAudio
internal import Dispatch
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class AudioSystem: Sendable {
    struct Target: Sendable {
        let uid: String
        let objectID: AudioObjectID
        var route: AudioDevice.Route?

        func query(_ address: AudioHardware.Address) -> HostQuery { .audioProperty(uid: uid, objectID: objectID, address: address.property) }
    }

    enum Scope: Sendable {
        case device(Target)
        case route(AudioDevice.Route)
    }

    static let shared = AudioSystem(AudioHardware())

    private let hardware: AudioHardware
    private let devices = AsyncLock(keyedBy: String.self)
    private let routes = AsyncLock(keyedBy: AudioDevice.Route.self)
    private let choices = Mutex<[AudioHardware.Address: Deferred<Void, Never>]>([:])
    private let revisions = Mutex<[String: Int]>([:])

    init(_ hardware: AudioHardware) { self.hardware = hardware }

    // --- [READINGS]

    func reading<Word: ConvertibleFromBytes, Value>(_ address: AudioHardware.Address, of target: Target, _ decode: (Word, HostQuery) throws(HostError) -> Value) -> Result<Value, HostError>? {
        let query = target.query(address)
        return hardware.contains(address) ? Result { () throws(HostError) in try decode(word(at: address, query), query) } : nil
    }

    func isSettable(_ address: AudioHardware.Address, of target: Target) -> Result<Bool, HostError>? {
        hardware.contains(address) ? Result { () throws(HostError) in try target.query(address).readAudio { try hardware.isSettable(address) } } : nil
    }

    private func word<Word: ConvertibleFromBytes>(at address: AudioHardware.Address, _ query: HostQuery) throws(HostError) -> Word { try query.word(query.readAudio { try hardware.read(address) }) }

    private func objects(at address: AudioHardware.Address, _ query: HostQuery) throws(HostError) -> [AudioObjectID] {
        let data = try query.readAudio { try hardware.read(address) }
        return stride(from: 0, to: data.count, by: MemoryLayout<AudioObjectID>.stride).map { offset in data.bytes.load(fromByteOffset: offset, as: AudioObjectID.self) }
    }

    private func members<Member>(of list: AudioHardware.Address, _ query: HostQuery, _ read: (AudioObjectID) throws(HostError) -> Member) throws(HostError) -> [Member] {
        try objects(at: list, query).map { objectID throws(HostError) -> Member? in
            do throws(HostError) { return try read(objectID) } catch {
                let isListed = try objects(at: list, query).contains(objectID)
                try HostError.require(error == .audio(query, AudioStatus(kAudioHardwareBadObjectError)) && !isListed, error)
                return nil
            }
        }.compactMap(\.self)
    }

    private func defaultDevice(of route: AudioDevice.Route) throws(HostError) -> AudioObjectID? {
        try objects(at: route.address, .audioRoute(route)).first { objectID in objectID != kAudioObjectUnknown }
    }

    private func device(_ objectID: AudioObjectID) throws(HostError) -> AudioDevice {
        let target = try Target(uid: hardware.identify(objectID).uid, objectID: objectID)
        return try hardware.describe(objectID, Result { () throws(HostError) in try controls(of: target, .output) + controls(of: target, .input) })
    }

    private func controls(of target: Target, _ direction: AudioHardwareDirection) throws(HostError) -> [AudioDevice.Control] {
        let elements: [UInt32] = try [kAudioObjectPropertyElementMain] + hardware.channels(target.objectID, direction)
        return elements.map { element in control(of: target, direction, element) }.filter { control in control.volume != nil || control.isMuted != nil }
    }

    private func control(of target: Target, _ direction: AudioHardwareDirection, _ element: UInt32) -> AudioDevice.Control {
        func at(_ selector: AudioObjectPropertySelector) -> AudioHardware.Address { AudioHardware.Address(selector, of: target.objectID, direction, element: element) }
        let (volume, mute) = (at(kAudioDevicePropertyVolumeScalar), at(kAudioDevicePropertyMute))
        return AudioDevice.Control(
            direction: direction, element: element, volume: reading(volume, of: target) { (level: Float, _) in level },
            volumeDecibelRange: reading(at(kAudioDevicePropertyVolumeRangeDecibels), of: target) { (bounds: SIMD2<Double>, query) throws(HostError) -> ClosedRange<Double> in
                try HostError.require(bounds.x <= bounds.y ? bounds.x...bounds.y : nil, or: .outOfRange(query, bounds.x))
            }, isMuted: reading(mute, of: target) { (word: UInt32, _) in word != 0 }, canSetVolume: isSettable(volume, of: target), canSetMute: isSettable(mute, of: target))
    }

    func allDevices() throws(HostError) -> [AudioDevice] { try members(of: .devices, .audioDevices, device).sorted { left, right in left.uid < right.uid } }

    func current(_ route: AudioDevice.Route) throws(HostError) -> AudioDevice? { try defaultDevice(of: route).map(device) }

    func processes() throws(HostError) -> (value: [AudioProcess], objects: [AudioObjectID]) {
        let read = try members(of: .processes, .audioProcesses) { objectID throws(HostError) in (objectID: objectID, process: try hardware.process(objectID)) }
        return (read.map(\.process).sorted { left, right in left.id < right.id }, read.map(\.objectID))
    }

    // --- [OBSERVATION]

    func observations<Value: Equatable & Sendable>(
        of root: AudioHardware.Address, _ read: @escaping @Sendable (AudioSystem) throws(HostError) -> (value: Value, objects: [AudioObjectID])
    ) -> some AsyncSequence<Result<Value, HostError>, Never> & Sendable {
        PerIterator { [self] in
            let listeners = AudioListeners(hardware)
            return listeners.wakes.readings { [self] in await settled(root, through: listeners, read) }
        }
    }

    @concurrent private func settled<Value: Sendable>(
        _ root: AudioHardware.Address, through listeners: AudioListeners, _ read: @Sendable (AudioSystem) throws(HostError) -> (value: Value, objects: [AudioObjectID])
    ) async -> Result<Value, HostError> {
        let reading = await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) { Result { () throws(HostError) in try read(self) } }
        do throws(HostError) {
            let isExtended = try listeners.follow(root, (try? reading.get())?.objects)
            return isExtended ? await settled(root, through: listeners, read) : reading.map { reading in reading.value }
        } catch { return .failure(error) }
    }

    // --- [ADMISSION]

    func admit(_ target: Target) throws(HostError) {
        let query = target.route.map(HostQuery.audioRoute) ?? .audioDevices
        let current = if let route = target.route { try defaultDevice(of: route) } else { try hardware.resolve(target.uid) }
        try HostError.require(query.require(current) == target.objectID, .superseded(query))
    }

    private func exclusively<Value>(_ scope: Scope, _ work: (Target) async throws(HostError) -> Value) async throws(HostError) -> Value {
        switch scope {
        case .device(let target):
            try await devices.withLock(for: target.uid) { () async throws(HostError) in
                try admit(target)
                return try await work(target)
            }
        case .route(let route):
            try await routes.withLock(for: route) { () async throws(HostError) in
                let objectID = try HostQuery.audioRoute(route).require(defaultDevice(of: route))
                return try await exclusively(.device(Target(uid: hardware.identify(objectID).uid, objectID: objectID, route: route)), work)
            }
        }
    }

    // --- [WRITES]

    private func write(_ change: AudioDevice.Change, to address: AudioHardware.Address, _ query: HostQuery) async throws(HostError) -> AudioDevice.Change {
        let data = RawSpan(bytesOf: change.word).withUnsafeBytes { bytes in unsafe Data(bytes) }
        let word: UInt32 = try query.word(await query.writeAudio { () async throws(any Error) in try await hardware.write(address, data) })
        return try HostError.require(change.reading(word).flatMap { answer in answer == change || change.is(\.volume) ? answer : nil }, or: .readBack(query, UInt64(word)))
    }

    private func readBack(_ change: AudioDevice.Change, at address: AudioHardware.Address, _ query: HostQuery) -> Result<AudioDevice.Change, HostError> {
        Result { () throws(HostError) in
            let word: UInt32 = try word(at: address, query)
            return try HostError.require(change.reading(word), or: .unrecognized(query, String(word)))
        }
    }

    private func submit<Value>(
        _ changes: [(address: AudioHardware.Address, change: AudioDevice.Change)], to target: Target, _ settled: ([AudioDevice.Change]) throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try changes.forEach { address, _ throws(HostError) in try HostError.require(isSettable(address, of: target)?.get() == true, .unsupported(target.query(address))) }
        var applied: [AudioDevice.Change] = []
        do throws(HostError) {
            try await changes.async.forEach { address, change async throws(HostError) in
                let query = target.query(address)
                try HostError.checkCancellation()
                try admit(target)
                do throws(HostError) { applied.append(try await write(change, to: address, query)) } catch {
                    throw .unconfirmedAudio(property: query, attempted: change, readBack: readBack(change, at: address, query), cause: error)
                }
            }
            return try settled(applied)
        } catch { throw applied.isEmpty ? error : .partialAudio(uid: target.uid, applied: applied, cause: error) }
    }

    @concurrent func set(
        _ change: AudioDevice.Change, _ direction: AudioHardwareDirection, _ element: UInt32 = kAudioObjectPropertyElementMain, on scope: Scope
    ) async throws(HostError) -> AudioDevice.Change {
        try await exclusively(scope) { target async throws(HostError) in
            revise(target.uid, by: direction == .output ? 1 : 0)
            let selector = change.is(\.volume) ? kAudioDevicePropertyVolumeScalar : kAudioDevicePropertyMute
            return try await submit([(AudioHardware.Address(selector, of: target.objectID, direction, element: element), change)], to: target) { applied in applied[0] }
        }
    }

    // --- [OUTPUTS]

    private func mute(of objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(kAudioDevicePropertyMute, of: objectID, .output) }

    private func volume(of objectID: AudioObjectID) -> AudioHardware.Address {
        let main = AudioHardware.Address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, of: objectID, .output)
        return hardware.contains(main) ? main : AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: objectID, .output)
    }

    func output(_ objectID: AudioObjectID) throws(HostError) -> AudioOutput {
        let (uid, name) = try hardware.identify(objectID)
        let target = Target(uid: uid, objectID: objectID)
        return try AudioOutput(
            id: objectID, uid: uid, name: name, volume: reading(volume(of: objectID), of: target) { (level: Float, _) in level }?.get(),
            isMuted: reading(mute(of: objectID), of: target) { (word: UInt32, _) in word != 0 }?.get())
    }

    func output(uid: String) throws(HostError) -> AudioOutput {
        let objectID = try HostQuery.audioDevices.require(hardware.resolve(uid))
        try HostError.require(!hardware.channels(objectID, .output).isEmpty, .unsupported(.audioOutput))
        return try output(objectID)
    }

    func defaultOutput() throws(HostError) -> AudioOutput? { try defaultDevice(of: .output).map(output) }

    private func gains(of objectID: AudioObjectID) throws(HostError) -> [AudioHardware.Address] {
        let elements: [UInt32] = try [kAudioObjectPropertyElementMain] + hardware.channels(objectID, .output)
        let volumes = elements.map { element in AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: objectID, .output, element: element) }
        return (volumes + [mute(of: objectID)]).filter(hardware.contains)
    }

    func outputChanges() -> some AsyncSequence<Result<AudioOutput?, HostError>, Never> & Sendable {
        observations(of: AudioDevice.Route.output.address) { system throws(HostError) in
            let output = try system.defaultOutput()
            return (output, output.map { output in [output.id] } ?? [])
        }
    }

    @concurrent func adjust(_ scope: Scope, _ adjusted: @Sendable (AudioOutput) throws(HostError) -> AudioOutput) async throws(HostError) -> AudioOutput {
        try await exclusively(scope) { target async throws(HostError) in try await adjust(target, adjusted) }
    }

    private func adjust(_ target: Target, _ adjusted: (AudioOutput) throws(HostError) -> AudioOutput) async throws(HostError) -> AudioOutput {
        let current = try output(target.objectID)
        let requested = try adjusted(current)
        let (volumeAddress, muteAddress) = (volume(of: target.objectID), mute(of: target.objectID))
        let level = requested.volume == current.volume ? nil : requested.volume.map { volume in (address: volumeAddress, change: AudioDevice.Change.volume(volume)) }
        let muted = requested.isMuted == current.isMuted ? nil : requested.isMuted.map { isMuted in (address: muteAddress, change: AudioDevice.Change.muted(isMuted)) }
        revise(target.uid)
        return try await submit([level, muted].compactMap(\.self), to: target) { _ throws(HostError) in try output(target.objectID) }
    }

    // --- [EDITS]

    @discardableResult private func revise(_ uid: String, by commands: Int = 1) -> Int {
        revisions.withLock { revisions in
            revisions[uid, default: 0] += commands
            return revisions[uid, default: 0]
        }
    }

    private func values(of target: Target) throws(HostError) -> [AudioHardware.Address: AudioDevice.Change] {
        let values = try gains(of: target.objectID).map { address throws(HostError) in
            (address, try readBack(address.property.mSelector == kAudioDevicePropertyMute ? .muted(false) : .volume(0), at: address, target.query(address)).get())
        }
        return Dictionary(values) { first, _ in first }
    }

    @concurrent func beginEdit(on output: AudioOutput) async throws(HostError) -> AudioOutput.Edit {
        let target = Target(uid: output.uid, objectID: output.id)
        return try await exclusively(.device(target)) { _ async throws(HostError) in
            let values = try values(of: target)
            try HostError.require(!values.isEmpty, .unsupported(.audioOutput))
            return try AudioOutput.Edit(original: self.output(target.objectID), values: values, revision: revise(target.uid), target: target, system: self)
        }
    }

    private func confirmed(by edit: AudioOutput.Edit) -> [AudioHardware.Address: AudioDevice.Change]? {
        let (confirmed, revision) = (edit.confirmed.withLock(\.self), revisions.withLock { revisions in revisions[edit.target.uid] })
        return confirmed?.revision == revision ? confirmed?.values : nil
    }

    private func during<Value>(_ edit: AudioOutput.Edit, _ work: ([AudioHardware.Address: AudioDevice.Change]) async throws(HostError) -> Value) async throws(HostError) -> Value {
        try await exclusively(.device(edit.target)) { _ async throws(HostError) in
            let current = try values(of: edit.target)
            try HostError.require(confirmed(by: edit) == current, .superseded(.audioOutput))
            defer {
                let settled = (revision: revise(edit.target.uid), values: (try? values(of: edit.target)) ?? [:])
                edit.confirmed.withLock { confirmed in confirmed = settled }
            }
            return try await work(current)
        }
    }

    @concurrent func apply(_ request: AudioOutput.Request, during edit: AudioOutput.Edit) async throws(HostError) -> AudioOutput {
        try await during(edit) { _ async throws(HostError) in try await adjust(edit.target) { output throws(HostError) in try output.adjusted(by: request) } }
    }

    @concurrent func commit(_ edit: AudioOutput.Edit) async throws(HostError) {
        defer { edit.close() }
        try await withTaskCancellationShield { () async throws(HostError) in
            try await devices.withLock(for: edit.target.uid) { () async throws(HostError) in try HostError.require(confirmed(by: edit) != nil, .superseded(.audioOutput)) }
        }
    }

    @concurrent func restore(_ edit: AudioOutput.Edit) async throws(HostError) {
        defer { edit.close() }
        try await withTaskCancellationShield { () async throws(HostError) in
            try await during(edit) { current async throws(HostError) in
                let isMuteFirst = edit.original.isMuted == true
                let changes = edit.values.filter { address, change in current[address] != change }.map { address, change in (address: address, change: change) }
                let ordered = changes.sorted { left, right in left.change.is(\.muted) == isMuteFirst && right.change.is(\.muted) != isMuteFirst }
                try await submit(ordered, to: edit.target) { _ throws(HostError) in
                    let settled = try values(of: edit.target)
                    let missed = edit.values.first { address, change in settled[address] != change }
                    try missed.map { address, _ in HostError.readBack(edit.target.query(address), UInt64(settled[address]?.word ?? 0)) }?.raise()
                }
            }
        }
    }

    // --- [CHOICES]

    private func choosing<Value: Sendable, C: Clock<Duration>>(
        _ address: AudioHardware.Address, _ query: HostQuery, holding interval: Duration, until deadline: C.Instant, clock: C,
        _ work: @escaping @Sendable (_ confirm: @escaping @Sendable (_ requested: AudioDevice.Change, _ original: AudioDevice.Change) async throws(HostError) -> Void) async throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try HostError.checkCancellation()
        try HostError.require(clock.now < deadline, .timedOut(query))
        let (replaced, submitted) = (Deferred<Void, Never>(), Deferred<AudioDevice.Change, Never>())
        choices.withLock { choices in exchange(&choices[address], with: replaced) }?.resolve()
        defer { choices.withLock { choices in choices[address] = choices[address] === replaced ? nil : choices[address] } }
        let confirm: @Sendable (AudioDevice.Change, AudioDevice.Change) async throws(HostError) -> Void = { [self] requested, original async throws(HostError) in
            switch requested {
            case original: return
            default:
                let reading = { @Sendable [self] in readBack(requested, at: address, query) }
                let unsettled: [Result<AudioDevice.Change, HostError>] = [.success(original), .success(.defaultDevice(kAudioObjectUnknown))]
                try HostError.require(clock.now.advanced(by: interval) < deadline, .timedOut(query))
                let listeners = AudioListeners(hardware)
                try listeners.follow(address)
                try HostError.checkCancellation()
                submitted.resolve(requested)
                _ = try await write(requested, to: address, query)
                try HostError.require(await listeners.wakes.contains { _ in !unsettled.contains(reading()) }, .cancelled)
                let isDisturbed = await Task.withDeadline(in: interval, clock: clock) { await listeners.wakes.contains { _ in reading() != .success(requested) } }
                try HostError.checkCancellation()
                let last = try reading().get()
                try HostError.require(isDisturbed == nil && last == requested, .superseded(query))
            }
        }
        do throws(HostError) {
            let value = try await Task.withDeadline(at: deadline, clock: clock) { () async throws(HostError) in
                try await Task.race({ () async throws(HostError) in try await work(confirm) }, against: { await replaced.outcome().map { _ in .failure(.superseded(query)) } })
            }
            try HostError.checkCancellation()
            return try HostError.require(value, or: .timedOut(query))
        } catch {
            let requested = try HostError.require(submitted.result, or: error).get()
            throw .unconfirmedAudio(property: query, attempted: requested, readBack: readBack(requested, at: address, query), cause: error)
        }
    }

    func select<C: Clock<Duration>>(_ uid: String, for route: AudioDevice.Route, until deadline: C.Instant, clock: C) async throws(HostError) -> AudioDevice {
        let query = HostQuery.audioRoute(route)
        return try await choosing(route.address, query, holding: .zero, until: deadline, clock: clock) { [self] confirm async throws(HostError) in
            let arrival = await observations(of: .devices) { system throws(HostError) in (try system.hardware.resolve(uid), []) }.first { device in device != .success(nil) }
            let arrived = try HostError.require(arrival, or: .cancelled).get()
            return try await routes.withLock(for: route) { () async throws(HostError) in
                let device = try device(HostQuery.audioDevices.require(hardware.resolve(uid)))
                try HostError.require(device.objectID == arrived, .superseded(.audioDevices))
                try HostError.require(device.canBeDefault(for: route).get(), .unsupported(query))
                let original = try defaultDevice(of: route) ?? kAudioObjectUnknown
                try await confirm(.defaultDevice(device.objectID), .defaultDevice(original))
                return try self.device(device.objectID)
            }
        }
    }

    func setListeningMode<C: Clock<Duration>>(
        _ mode: AudioDevice.ListeningMode, on device: AudioDevice, confirmingFor interval: Duration, until deadline: C.Instant, clock: C
    ) async throws(HostError) -> (previous: AudioDevice.ListeningMode, current: AudioDevice.ListeningMode) {
        let address = AudioDevice.ListeningMode.address(on: device.objectID)
        let query = device.target.query(address)
        return try await choosing(address, query, holding: interval, until: deadline, clock: clock) { [self] confirm async throws(HostError) in
            try await exclusively(.device(device.target)) { _ async throws(HostError) in
                let listening = try HostError.require(listening(on: device), or: .unsupported(query))
                let previous = try HostError.require(listening.current, or: .unsupported(query)).get()
                let admitted: Set<AudioDevice.ListeningMode> = try mode == previous ? [mode] : listening.requestableModes
                try HostError.require(admitted.contains(mode), .unsupported(query))
                try await confirm(.listeningMode(mode), .listeningMode(previous))
                return (previous: previous, current: mode)
            }
        }
    }
}
