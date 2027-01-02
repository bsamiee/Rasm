internal import AsyncAlgorithms
private import CDarwin.CoreAudio
internal import CasePathsCore
internal import Concurrency
internal import CoreAudio
internal import Dispatch
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct AudioSystem: Sendable {
    struct Target: Equatable, Sendable {
        let uid: String
        let objectID: AudioObjectID
        var generation: UInt64 = 0
        var route: AudioDevice.Route?

        var query: HostQuery { route.map(HostQuery.audioRoute) ?? .audioDevices }

        func query(_ address: AudioHardware.Address) -> HostQuery { .audioProperty(uid: uid, objectID: objectID, address: address.property) }
    }

    enum Scope: Sendable {
        case device(Target)
        case route(AudioDevice.Route)
    }

    struct Selection: Hashable, Sendable {
        let route: AudioDevice.Route
        let uid: String
    }

    static let shared = AudioSystem(AudioHardware())

    let hardware: AudioHardware
    let listeners: AudioListeners

    init(_ hardware: AudioHardware, listeners: AudioListeners? = nil) { (self.hardware, self.listeners) = (hardware, listeners ?? AudioListeners(hardware)) }

    // --- [READINGS]

    private func field<Value>(_ address: AudioHardware.Address, of target: Target, _ read: (AudioHardware.Address, HostQuery) throws(HostError) -> Value) -> Result<Value, HostError>? {
        do throws(HostError) { return try hardware.property(address).map { property throws(HostError) in .success(try read(property.resolved, target.query(address))) } } catch {
            return .failure(error)
        }
    }

    func reading<Word: ConvertibleFromBytes, Value>(_ address: AudioHardware.Address, of target: Target, _ decode: (Word, HostQuery) throws(HostError) -> Value) -> Result<Value, HostError>? {
        field(address, of: target) { resolved, query throws(HostError) in try decode(word(at: resolved, query), query) }
    }

    static func flag(_ word: UInt32, _ query: HostQuery) throws(HostError) -> Bool { try HostError.require(word <= 1 ? word != 0 : nil, or: .unrecognized(query, String(word))) }
    private static func level(_ level: Float, _ query: HostQuery) throws(HostError) -> Float { try HostError.require((0...1).contains(level) ? level : nil, or: .outOfRange(query, Double(level))) }

    func isSettable(_ address: AudioHardware.Address, of target: Target) -> Result<Bool, HostError>? {
        field(address, of: target) { resolved, query throws(HostError) in try query.readAudio { try hardware.isSettable(resolved) } }
    }

    func allDevices() throws(HostError) -> [AudioDevice] {
        let generation = listeners.generation
        let devices = try members(of: .devices, device)
        try HostError.require(generation == listeners.generation, .superseded(.audioDevices))
        try HostError.require(Set(devices.map(\.uid)).count == devices.count, .unsupported(.audioDevices))
        return devices.sorted { left, right in left.uid < right.uid }
    }
    func current(_ route: AudioDevice.Route) throws(HostError) -> AudioDevice? {
        let generation = listeners.generation
        let current = try defaultDevice(of: route).map(device)
        try HostError.require(generation == listeners.generation, .superseded(.audioRoute(route)))
        return current
    }

    func processes() throws(HostError) -> [AudioProcess] {
        let generation = listeners.generation
        let processes = try members(of: .processes) { id throws(HostError) in
            var process = try hardware.process(id)
            process.generation = generation
            return process
        }
        try HostError.require(generation == listeners.generation, .superseded(.audioProcesses))
        return processes.sorted { left, right in left.id < right.id }
    }

    private func word<Word: ConvertibleFromBytes>(at address: AudioHardware.Address, _ query: HostQuery) throws(HostError) -> Word { try query.word(query.readAudio { try hardware.read(address) }) }

    func objects(at address: AudioHardware.Address, fresh: Bool = false) throws(HostError) -> [AudioObjectID] {
        let query = address.query
        let source = fresh ? listeners.hardware : hardware
        let data = try query.readAudio { try source.read(address) }
        switch query {
        case .audioRoute: return [try query.word(data)]
        default:
            try HostError.require(data.count.isMultiple(of: MemoryLayout<AudioObjectID>.stride), .unsupported(query))
            return stride(from: 0, to: data.count, by: MemoryLayout<AudioObjectID>.stride).map { offset in data.bytes.load(fromByteOffset: offset, as: AudioObjectID.self) }
        }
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

    private func target(for route: AudioDevice.Route) throws(HostError) -> Target? {
        let generation = listeners.generation
        let target = try defaultDevice(of: route).map { id throws(HostError) in
            let uid = try hardware.uid(id)
            try HostError.require(!uid.isEmpty, .absent(.audioDevices))
            return Target(uid: uid, objectID: id, generation: generation, route: route)
        }
        try HostError.require(generation == listeners.generation, .superseded(.audioRoute(route)))
        return target
    }

    func device(uid: String) throws(HostError) -> AudioDevice {
        try HostError.require(!uid.isEmpty, .absent(.audioDevices))
        let generation = listeners.generation
        let id = try HostQuery.audioDevices.require(hardware.resolve(uid))
        let target = Target(uid: uid, objectID: id, generation: generation)
        return try withControls(describe(target))
    }

    private func device(_ objectID: AudioObjectID) throws(HostError) -> AudioDevice {
        let generation = listeners.generation
        var description = try hardware.device(objectID)
        try HostError.require(!description.uid.isEmpty, .absent(.audioDevices))
        description.generation = generation
        return try withControls(description)
    }

    private func withControls(_ description: AudioDevice) throws(HostError) -> AudioDevice {
        var device = description
        let target = description.target
        let snapshot = hardware.resolveProperty == nil ? AudioSystem(hardware.snapshot(), listeners: listeners) : self
        device.controls = Result { () throws(HostError) in try snapshot.controls(of: target, .output) + snapshot.controls(of: target, .input) }
        try HostError.require(hardware.uid(target.objectID) == target.uid && target.generation == listeners.generation, .superseded(.audioDevices))
        return device
    }

    private func describe(_ target: Target) throws(HostError) -> AudioDevice {
        var device = try hardware.device(target.objectID)
        try HostError.require(device.uid == target.uid && target.generation == listeners.generation, .superseded(.audioDevices))
        device.generation = target.generation
        return device
    }

    func accessory<Value>(on device: AudioDevice, directions: [AudioHardwareDirection] = [.output], _ read: () -> Value?) throws(HostError) -> Value? {
        try locate(device.target)
        let supported = try hardware.supports(device.target, in: directions, bluetooth: true)
        let result = supported ? read() : nil
        try admit(device.target)
        return result
    }

    private func controls(of target: Target, _ direction: AudioHardwareDirection) throws(HostError) -> [AudioDevice.Control] {
        try hardware.elements(of: target.objectID, direction).compactMap { element in
            let control = control(of: target, direction, element)
            return control.volume != nil || control.isMuted != nil || control.volumeDecibelRange != nil ? control : nil
        }
    }

    private func control(of target: Target, _ direction: AudioHardwareDirection, _ element: UInt32) -> AudioDevice.Control {
        func at(_ selector: AudioObjectPropertySelector) -> AudioHardware.Address { AudioHardware.Address(selector, of: target.objectID, direction, element: element) }
        let (volume, mute) = (at(kAudioDevicePropertyVolumeScalar), at(kAudioDevicePropertyMute))
        return AudioDevice.Control(
            direction: direction, element: element, volume: reading(volume, of: target, Self.level),
            volumeDecibelRange: reading(at(kAudioDevicePropertyVolumeRangeDecibels), of: target) { (bounds: SIMD2<Double>, query) throws(HostError) -> ClosedRange<Double> in
                try HostError.require(bounds.x.isFinite && bounds.y.isFinite && bounds.x <= bounds.y ? bounds.x...bounds.y : nil, or: .outOfRange(query, bounds.x))
            }, isMuted: reading(mute, of: target, Self.flag), canSetVolume: isSettable(volume, of: target), canSetMute: isSettable(mute, of: target))
    }

    // --- [ADMISSION]

    private func locate(_ target: Target) throws(HostError) {
        let query = target.query
        try HostError.require(target.generation == listeners.generation, .superseded(query))
        try HostError.require(!target.uid.isEmpty, .absent(query))
        let current =
            switch target.route {
            case let route?: try defaultDevice(of: route)
            case nil: try hardware.resolve(target.uid)
            }
        try HostError.require(current == target.objectID, current == nil && target.route == nil ? .absent(query) : .superseded(query))
    }

    private func admit(_ target: Target) throws(HostError) {
        try locate(target)
        try HostError.require(hardware.uid(target.objectID) == target.uid && target.generation == listeners.generation, .superseded(target.query))
    }

    private func admit(_ target: Target, at property: AudioHardware.Property) throws(HostError) {
        try admit(target)
        try HostError.require(hardware.property(property.requested) == property, .superseded(target.query(property.address)))
    }

    private func pin(_ scope: Scope) throws(HostError) -> Target {
        switch scope {
        case .device(let target):
            try admit(target)
            return target
        case .route(let route): return try HostQuery.audioRoute(route).require(target(for: route))
        }
    }

    // --- [WRITES]

    @concurrent func set(
        _ change: AudioDevice.Change, _ direction: AudioHardwareDirection, _ element: UInt32 = kAudioObjectPropertyElementMain, on scope: Scope
    ) async throws(HostError) -> AudioDevice.Change {
        let selector = change.is(\.volume) ? kAudioDevicePropertyVolumeScalar : kAudioDevicePropertyMute
        return try await update(selector, direction, element, on: scope) { _, _ in change }
    }

    @concurrent func toggleInputMute() async throws(HostError) -> Bool {
        let applied = try await update(kAudioDevicePropertyMute, .input, kAudioObjectPropertyElementMain, on: .route(.input)) { target, property throws(HostError) in
            let query = target.query(property.address)
            return .muted(try !Self.flag(word(at: property.resolved, query), query))
        }
        return applied.word != 0
    }

    private func update(
        _ selector: AudioObjectPropertySelector, _ direction: AudioHardwareDirection, _ element: UInt32, on scope: Scope, next: (Target, AudioHardware.Property) throws(HostError) -> AudioDevice.Change
    ) async throws(HostError) -> AudioDevice.Change {
        try HostError.require((direction == .input || direction == .output) && element != kAudioObjectPropertyElementWildcard, .unsupported(.audioDevices))
        return try await command(on: scope) { target throws(HostError) in
            let address = AudioHardware.Address(selector, of: target.objectID, direction, element: element)
            return try HostError.require(hardware.property(address), or: .unsupported(target.query(address)))
        } changes: { target, property throws(HostError) in
            [(property, try next(target, property))]
        } settled: { _, applied throws(HostError) in
            try HostQuery.audioDevices.require(applied.first)
        }
    }

    private func command<Binding: Equatable, Value>(
        on scope: Scope, during edit: AudioOutput.Edit? = nil, through subscription: AudioListeners.Claim? = nil, bind: (Target) throws(HostError) -> Binding,
        changes: (Target, Binding) throws(HostError) -> [(AudioHardware.Property, AudioDevice.Change)], settled: (Target, [AudioDevice.Change]) throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try HostError.checkCancellation()
        let target = try pin(scope)
        let binding = try bind(target)
        let claim = subscription ?? AudioListeners.Claim(listeners)
        var applied: [AudioDevice.Change] = []
        do throws(HostError) {
            return try await HostError.withCleanup { () async throws(HostError) in
                try await listeners.follow(claim, .restarts)
                func perform() async throws(HostError) -> Value {
                    try await listeners.devices.withLock(for: target.uid) { () async throws(HostError) in
                        try admit(target)
                        try HostError.require(bind(target) == binding, .superseded(target.query))
                        let writes = try changes(target, binding)
                        try await submit(writes, to: target, using: claim, during: edit, applied: &applied)
                        let value = try settled(target, applied)
                        try HostError.checkCancellation()
                        return value
                    }
                }
                return switch target.route {
                case let route?: try await listeners.routes.withLock(for: route, perform)
                case nil: try await perform()
                }
            } cleanup: { () async throws(HostError) in
                let failure = subscription == nil ? await claim.finish() : nil
                try failure?.raise()
            }
        } catch { throw applied.isEmpty ? error : .partialAudio(uid: target.uid, applied: applied, cause: error) }
    }

    private func write(_ change: AudioDevice.Change, to address: AudioHardware.Address, _ query: HostQuery) async throws(HostError) -> AudioDevice.Change {
        let data = RawSpan(bytesOf: change.word).withUnsafeBytes { bytes in unsafe Data(bytes) }
        let word: UInt32 = try query.word(await query.writeAudio { () async throws(any Error) in try await hardware.write(address, data) })
        return try HostError.require(change.reading(word).flatMap { answer in answer == change || change.is(\.volume) ? answer : nil }, or: .readBack(query, UInt64(word)))
    }

    private func readBack(_ change: AudioDevice.Change, at property: AudioHardware.Property, on target: Target) -> Result<AudioDevice.Change, HostError> {
        let device = Target(uid: target.uid, objectID: target.objectID, generation: target.generation)
        let query = device.query(property.address)
        return Result { () throws(HostError) in
            try admit(device, at: property)
            let word: UInt32 = try word(at: property.resolved, query)
            try admit(device, at: property)
            return try HostError.require(change.reading(word), or: .unrecognized(query, String(word)))
        }
    }

    private func submit(
        _ writes: [(AudioHardware.Property, AudioDevice.Change)], to target: Target, using claim: AudioListeners.Claim, during edit: AudioOutput.Edit?, applied: inout [AudioDevice.Change]
    ) async throws(HostError) {
        try await listeners.require(claim, for: target.query)
        try admit(target)
        try writes.forEach { property, _ throws(HostError) in
            let query = target.query(property.address)
            try HostError.require(hardware.property(property.requested) == property, .superseded(query))
            try HostError.require(query.readAudio { try hardware.isSettable(property.resolved) }, .unsupported(query))
        }
        try HostError.checkCancellation()
        let replaces = edit == nil && (writes.isEmpty || writes.contains { $0.0.address.property.mScope == kAudioObjectPropertyScopeOutput })
        let previous = listeners.edits.withLock { replaces ? $0.removeValue(forKey: target.uid) : nil }
        try await previous?.claim.close()
        try await writes.async.forEach { property, change async throws(HostError) in
            let query = target.query(property.address)
            let previous = try edit?.ownedState().values[property]
            try admit(target, at: property)
            try HostError.checkCancellation()
            let submitted = previous == change ? nil : await Result { () async throws(HostError) in try await write(change, to: property.resolved, query) }
            switch submitted {
            case nil: break
            case .failure(let cause)?:
                let read = withTaskCancellationShield { readBack(change, at: property, on: target) }
                let interrupted = Task.isCancelled && cause != .cancelled ? HostError.cancelled : nil
                await withTaskCancellationShield { await listeners.reconcile(claim, at: property.resolved) }
                throw .unconfirmedAudio(property: query, attempted: change, readBack: read, cause: cause.adding([interrupted]))
            case .success(let confirmed)?:
                applied.append(confirmed)
                await withTaskCancellationShield { await listeners.reconcile(claim, at: property.resolved) }
                try await listeners.require(claim, for: query)
                try admit(target, at: property)
                try edit?.record(confirmed, at: property)
            }
        }
        _ = try edit?.ownedState()
        try HostError.checkCancellation()
    }

    // --- [OUTPUTS]

    private func value(of property: AudioHardware.Property, on target: Target) throws(HostError) -> AudioDevice.Change {
        let query = target.query(property.address)
        return switch property.address.property.mSelector {
        case kAudioDevicePropertyMute: .muted(try Self.flag(word(at: property.resolved, query), query))
        default: .volume(try Self.level(word(at: property.resolved, query), query))
        }
    }

    private func levels(_ target: Target, at properties: [AudioHardware.Property]) throws(HostError) -> (volume: Float?, isMuted: Bool?) {
        let values = try properties.map { property throws(HostError) in try value(of: property, on: target) }
        return (values.compactMap { $0[case: \.volume] }.first, values.compactMap { $0[case: \.muted] }.first)
    }

    private func output(_ target: Target) throws(HostError) -> AudioOutput {
        let name = try hardware.name(target.objectID)
        let current = try levels(target, at: hardware.mainOutput(target.objectID))
        try HostError.require(hardware.uid(target.objectID) == target.uid && target.generation == listeners.generation, .superseded(.audioOutput))
        return AudioOutput(id: target.objectID, uid: target.uid, name: name, volume: current.volume, isMuted: current.isMuted, generation: target.generation)
    }

    func output(_ objectID: AudioObjectID) throws(HostError) -> AudioOutput {
        let generation = listeners.generation
        let uid = try hardware.uid(objectID)
        try HostError.require(!uid.isEmpty, .absent(.audioDevices))
        return try output(Target(uid: uid, objectID: objectID, generation: generation))
    }

    func output(uid: String) throws(HostError) -> AudioOutput {
        try HostError.require(!uid.isEmpty, .absent(.audioDevices))
        let generation = listeners.generation
        let objectID = try HostQuery.audioDevices.require(hardware.resolve(uid))
        let target = Target(uid: uid, objectID: objectID, generation: generation)
        try HostError.require(hardware.supports(target, in: [.output], bluetooth: false), .unsupported(.audioOutput))
        let output = try output(target)
        try admit(target)
        return output
    }

    func defaultOutput() throws(HostError) -> AudioOutput? {
        let generation = listeners.generation
        let current = try defaultDevice(of: .output).map(output)
        try HostError.require(generation == listeners.generation, .superseded(.audioOutput))
        return current
    }

    func outputChanges() -> some AsyncSequence<Result<AudioOutput?, HostError>, Never> & Sendable {
        observations(of: AudioDevice.Route.output.address, reading: .output) { system throws(HostError) in try system.defaultOutput() }
    }

    @discardableResult @concurrent func apply(_ request: AudioOutput.Request, to scope: Scope = .route(.output), during edit: AudioOutput.Edit? = nil) async throws(HostError) -> AudioOutput {
        try await apply(request, to: scope, during: edit) { target, _ throws(HostError) in try output(target) }
    }

    @concurrent func apply(_ request: AudioOutput.Request, through claim: AudioListeners.Claim) async throws(HostError) {
        try await apply(request, to: .route(.output), during: nil, through: claim) { _, _ in }
    }

    private func apply<Value>(
        _ request: AudioOutput.Request, to scope: Scope, during edit: AudioOutput.Edit?, through claim: AudioListeners.Claim? = nil, settled: (Target, [AudioDevice.Change]) throws(HostError) -> Value
    ) async throws(HostError) -> Value {
        try request.requireFiniteGain()
        return try await command(on: scope, during: edit, through: claim) { target throws(HostError) in
            try hardware.mainOutput(target.objectID, includingGain: request.gain != nil)
        } changes: { target, properties throws(HostError) in
            let current = try levels(target, at: properties)
            let requested = try request.applying(to: current.volume, muted: current.isMuted)
            return properties.compactMap { property in
                switch property.address.property.mSelector {
                case kAudioDevicePropertyMute: requested.isMuted == current.isMuted ? nil : requested.isMuted.map { (property, .muted($0)) }
                default: requested.volume == current.volume ? nil : requested.volume.map { (property, .volume($0)) }
                }
            }
        } settled: { target, applied throws(HostError) in
            let result = try settled(target, applied)
            try admit(target)
            return result
        }
    }

    // --- [EDITS]

    @concurrent func beginEdit(on output: AudioOutput) async throws(HostError) -> AudioOutput.Edit {
        let target = output.target
        let claim = AudioListeners.Claim(listeners)
        do throws(HostError) {
            try await listeners.follow(claim, .devices)
            return try await listeners.devices.withLock(for: target.uid) { () async throws(HostError) in
                try admit(target)
                _ = try await listeners.observe(claim, .devices, objects: [target.objectID], reading: .output, in: self)
                let state = try capture(target)
                let original = try self.output(target)
                let edit = AudioOutput.Edit(original: original, initial: state, system: self)
                try await listeners.require(claim, for: .audioOutput)
                try HostError.checkCancellation()
                try HostError.require(capture(target) == state, .superseded(.audioOutput))
                let previous = listeners.edits.withLock { $0.removeValue(forKey: target.uid) }
                try await previous?.claim.close()
                try await listeners.require(claim, for: .audioOutput)
                try admit(target)
                listeners.edits.withLock { $0[target.uid] = (ObjectIdentifier(edit), state, claim) }
                return edit
            }
        } catch { throw error.adding([await claim.finish()]) }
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
        try await withTaskCancellationShield { () async throws(HostError) in
            try await listeners.devices.withLock(for: edit.target.uid) { () async throws(HostError) in
                var applied: [AudioDevice.Change] = []
                do throws(HostError) {
                    try await HostError.withCleanup { () async throws(HostError) in
                        let claim = try HostError.require(listeners.edits.withLock { $0[edit.target.uid]?.claim }, or: .superseded(.audioOutput))
                        try await listeners.require(claim, for: .audioOutput)
                        let current = try edit.ownedState()
                        let changed = edit.initial.values.filter { property, original in current.values[property] != original }
                        let ordered = changed.sorted { left, right in
                            switch (left.value, right.value) {
                            case (.muted, .volume): edit.original.isMuted == true
                            case (.volume, .muted): edit.original.isMuted != true
                            default: left.key.isVirtual != right.key.isVirtual ? left.key.isVirtual : left.key.address.property.mElement < right.key.address.property.mElement
                            }
                        }
                        try await submit(ordered, to: edit.target, using: claim, during: edit, applied: &applied)
                        let settled = try edit.ownedState()
                        let missed = edit.initial.values.first { property, value in settled.values[property] != value }
                        try missed.flatMap { property, _ in settled.values[property].map { HostError.readBack(edit.target.query(property.address), UInt64($0.word)) } }?.raise()
                    } cleanup: { () async throws(HostError) in
                        try await close(edit)?.close()
                    }
                } catch { throw applied.isEmpty ? error : .partialAudio(uid: edit.target.uid, applied: applied, cause: error) }
            }
        }
    }

    @discardableResult func close(_ edit: AudioOutput.Edit) -> AudioListeners.Claim? {
        listeners.edits.withLock { edits in edits[edit.target.uid]?.owner == ObjectIdentifier(edit) ? edits.removeValue(forKey: edit.target.uid)?.claim : nil }
    }

    func capture(_ target: Target) throws(HostError) -> AudioOutput.Edit.State {
        try admit(target)
        let properties = try hardware.mainOutput(target.objectID)
        try HostError.require(!properties.isEmpty, .unsupported(.audioOutput))
        let channels: ([AudioHardware.Property], [AudioHardware.Address: Data]) = try properties.contains(where: \.isVirtual) ? hardware.contributors(to: target.objectID) : ([], [:])
        let values = try (properties + channels.0).map { property throws(HostError) in (property, try value(of: property, on: target)) }
        try admit(target)
        return AudioOutput.Edit.State(values: Dictionary(uniqueKeysWithValues: values), configuration: channels.1)
    }

    // --- [SELECTION]

    private enum Choice<Value: Sendable>: Sendable {
        case retry
        case unchanged(Value)
        case request(AudioDevice.Change, @Sendable () throws(HostError) -> Value?)
    }

    private enum Confirmation<Value: Sendable, Instant: InstantProtocol>: Sendable {
        case waiting
        case baseline(UInt64)
        case hold(Instant)
        case confirmed(Value)
    }

    func select<C: Clock<Duration>>(_ uid: String, for route: AudioDevice.Route, until deadline: C.Instant, clock: C) async throws(HostError) -> AudioDevice {
        let query = HostQuery.audioRoute(route)
        try HostError.require(!uid.isEmpty, .absent(query))
        let last = Mutex<Result<String?, HostError>?>(nil)
        @Sendable func current() -> Result<Target?, HostError> {
            let result = Result { () throws(HostError) in try target(for: route) }
            last.withLock { $0 = result.map { $0?.uid } }
            return result
        }
        return try await choosing(route.address, query, reading: .selection(route), until: deadline, clock: clock) { submitted, error in
            .selection(route: route, uid: uid, submitted: submitted != nil, last: last.withLock(\.self), cause: error)
        } mount: { [self] claim async throws(HostError) in
            try await listeners.follow(claim, route.address, members: [.devices])
            let arrival = await claim.wakes.readings { [self] in
                await Result { () async throws(HostError) in
                    try await listeners.require(claim, for: query)
                    return try hardware.resolve(uid)
                }
            }.first { $0 != .success(nil) }
            let object = try HostQuery.audioDevices.require(HostError.require(arrival, or: .cancelled).get())
            return Target(uid: uid, objectID: object, generation: listeners.generation, route: route)
        } prepare: { [self] endpoint throws(HostError) in
            @Sendable func candidate() throws(HostError) -> AudioDevice {
                let device = Target(uid: uid, objectID: endpoint.objectID, generation: endpoint.generation)
                try locate(device)
                let description = try describe(device)
                try HostError.require(description.canBeDefault(for: route).get(), .unsupported(query))
                return description
            }
            let selected = try candidate()
            let original = try current().get()
            switch original {
            case endpoint?: return .unchanged(try withControls(selected))
            case let previous? where previous.uid == uid: throw .superseded(query)
            default:
                return .request(.defaultDevice(endpoint.objectID)) { [self] () throws(HostError) in
                    let observed = try current().get()
                    try HostError.require(observed == endpoint || observed == original || observed == nil, .superseded(query))
                    let live = try candidate()
                    return try observed == endpoint ? withControls(live) : nil
                }
            }
        } finalRead: {
            _ = current()
        }
    }

    func share<C: Clock<Duration>>(_ selection: Selection, until deadline: C.Instant, clock: C) async throws(HostError) -> AudioDevice {
        try await listeners.selections.value(for: selection) { () async throws(HostError) in try await select(selection.uid, for: selection.route, until: deadline, clock: clock) }
    }

    func destination(for route: AudioDevice.Route, preferring preferences: [AudioDevice.ID]) -> AudioDevice.ID? {
        preferences.first { uid in
            let eligibility = Result { () throws(HostError) in try hardware.resolve(uid).map { id throws(HostError) in try hardware.device(id).canBeDefault(for: route).get() } }
            return eligibility == .success(true)
        }
    }

    @concurrent func keep<C: Clock<Duration>>(
        _ preferences: [String], on route: AudioDevice.Route, within limit: Duration, clock: C, onChange: @Sendable (Result<AudioDevice, HostError>) async -> Void
    ) async {
        let wanted = observations(of: .devices, reading: .selection(route)) { system in system.destination(for: route, preferring: preferences) }
        let current = observations(of: route.address, reading: .selection(route)) { system throws(HostError) in try system.target(for: route)?.uid }
        let strays = combineLatest(wanted, current).compactMap { wanted, _ -> String? in
            switch (wanted, Result { () throws(HostError) in try target(for: route)?.uid }) {
            case (.success(let uid?), .success(let held)) where uid != held: uid
            default: nil
            }
        }
        await strays.map { uid in await Result { () async throws(HostError) in try await share(Selection(route: route, uid: uid), until: clock.now.advanced(by: limit), clock: clock) } }.prefix { _ in
            !Task.isCancelled
        }.forEach(onChange)
    }

    func setListeningMode<C: Clock<Duration>>(
        _ mode: AudioDevice.ListeningMode, on device: AudioDevice, confirmingFor interval: Duration, until deadline: C.Instant, clock: C
    ) async throws(HostError) -> (previous: AudioDevice.ListeningMode, current: AudioDevice.ListeningMode) {
        let address = AudioHardware.Address(kAudioDevicePropertyListeningMode, of: device.objectID)
        let query = device.target.query(address)
        let mask = device.target.query(.init(kAudioDevicePropertyListeningModeCapabilities, of: device.objectID))
        let requested = AudioDevice.Change.listeningMode(mode)
        let last = Mutex<Result<AudioDevice.Change, HostError>?>(nil)
        try HostError.require(interval > .zero, .outOfRange(query, interval / .seconds(1)))
        try HostError.require(device.generation == listeners.generation, .superseded(.audioDevices))
        return try await choosing(address, query, reading: .listening(device), confirmingFor: interval, until: deadline, clock: clock) { submitted, error in
            submitted.map { .unconfirmedAudio(property: query, attempted: $0, readBack: last.withLock(\.self) ?? .failure(error), cause: error) } ?? error
        } mount: { [self] claim async throws(HostError) in
            try await listeners.follow(claim, .devices)
            return device.target
        } prepare: { [self] _ throws(HostError) in
            let reading = try HostError.require(listening(on: device), or: .unsupported(query))
            let previous = try HostError.require(reading.current, or: .unsupported(query)).get()
            switch previous {
            case mode: return .unchanged((previous, mode))
            default:
                try HostError.require(reading.capabilities?.get().advertised.contains(mode) == true, .unsupported(mask))
                try HostError.require(reading.isSettable?.get() == true, .unsupported(query))
                return .request(requested) { [self] () throws(HostError) in
                    let state = try HostError.require(listening(on: device), or: .superseded(query))
                    let current = try HostError.require(state.current, or: .superseded(query)).get()
                    last.withLock { $0 = .success(.listeningMode(current)) }
                    try HostError.require(current == previous || current == mode, .superseded(query).adding([.readBack(query, UInt64(current.rawValue))]))
                    try HostError.require(state.capabilities?.get().advertised.contains(mode) == true, .superseded(mask))
                    try HostError.require(state.isSettable?.get() == true, .superseded(query))
                    return current == mode ? (previous, current) : nil
                }
            }
        } finalRead: { [self] in
            let reading = readBack(requested, at: AudioHardware.Property(requested: address, resolved: address), on: device.target)
            last.withLock { $0 = reading }
        }
    }

    private func confirm<Value: Sendable, C: Clock<Duration>>(
        _ read: @escaping @Sendable () throws(HostError) -> Value?, after submission: AudioListeners.Signal, at address: AudioHardware.Address, using claim: AudioListeners.Claim, for query: HostQuery,
        interval: Duration, until deadline: C.Instant, clock: C
    ) async throws(HostError) -> Value {
        let result = await withDiscardingTaskGroup { group -> Result<Value, HostError> in
            defer { group.cancelAll() }
            var events = claim.wakes.makeAsyncIterator()
            var baseline = submission.revision
            var end: C.Instant?
            claim.wake.yield()
            do throws(HostError) {
                while await events.next() != nil {
                    try HostError.checkCancellation()
                    let start = clock.now
                    try HostError.require(start < deadline, .timedOut(query))
                    let before = try await listeners.coverage(claim, for: query) { $0 }
                    let signal = try HostError.require(before[address], or: .superseded(query))
                    try HostError.require(signal.id == submission.id, .superseded(query))
                    let observed = try read()
                    let sampled = clock.now
                    let after = try await listeners.coverage(claim, for: query) { $0 }
                    let latest = try HostError.require(after[address], or: .superseded(query))
                    try HostError.require(latest.id == submission.id, .superseded(query))
                    let settled = after == before
                    try HostError.checkCancellation()
                    try HostError.require(clock.now < deadline, .timedOut(query))
                    let progress: Confirmation<Value, C.Instant> =
                        switch (end, observed) {
                        case (.some, nil): throw HostError.superseded(query)
                        case (nil, nil): .baseline(latest.revision)
                        case (nil, let value?) where settled && signal.revision != baseline: interval == .zero ? .confirmed(value) : .hold(sampled.advanced(by: interval))
                        case (let end?, let value?) where settled && start >= end: .confirmed(value)
                        default: .waiting
                        }
                    switch progress {
                    case .waiting: continue
                    case .baseline(let revision): baseline = revision
                    case .confirmed(let value): return .success(value)
                    case .hold(let instant):
                        end = instant
                        group.addTask {
                            do {
                                try await clock.sleep(until: instant, tolerance: nil)
                                claim.wake.yield()
                            } catch { claim.wake.finish() }
                        }
                    }
                }
                return .failure(.cancelled)
            } catch { return .failure(error) }
        }
        return try result.get()
    }

    private func choosing<Value: Sendable, C: Clock<Duration>>(
        _ address: AudioHardware.Address, _ query: HostQuery, reading: AudioListeners.Reading, confirmingFor interval: Duration = .zero, until deadline: C.Instant, clock: C,
        failure: (AudioDevice.Change?, HostError) -> HostError, mount: @escaping @Sendable (AudioListeners.Claim) async throws(HostError) -> Target,
        prepare: @escaping @Sendable (Target) throws(HostError) -> Choice<Value>, finalRead: @escaping @Sendable () -> Void
    ) async throws(HostError) -> Value {
        try HostError.checkCancellation()
        try HostError.require(clock.now < deadline, .timedOut(query))
        let replaced = Deferred<Void, Never>()
        listeners.choices.withLock { exchange(&$0[query], with: replaced) }?.resolve()
        let claim = AudioListeners.Claim(listeners)
        let submitted = Mutex<AudioDevice.Change?>(nil)
        let interrupted = Mutex<HostError?>(nil)
        @Sendable func perform(on target: Target) async throws(HostError) -> Value {
            var events = claim.wakes.makeAsyncIterator()
            claim.wake.yield()
            while await events.next() != nil {
                try HostError.checkCancellation()
                try HostError.require(clock.now < deadline, .timedOut(query))
                try HostError.require(target.generation == listeners.generation, .superseded(query))
                _ = try await listeners.observe(claim, target.route?.address ?? .devices, objects: [target.objectID], reading: reading, in: self)
                let before = try await listeners.coverage(claim, for: query) { $0 }
                let proposed = Result { () throws(HostError) in try prepare(target) }
                let decision = try await listeners.coverage(claim, for: query) { [listeners] current throws(HostError) -> Choice<Value> in
                    let decision = try current == before ? proposed.get() : .retry
                    try HostError.checkCancellation()
                    return try listeners.choices.withLock { choices throws(HostError) in
                        try HostError.require(choices[query] === replaced, .superseded(query))
                        switch decision {
                        case .unchanged, .retry: try HostError.require(clock.now < deadline, .timedOut(query))
                        case .request(let change, _):
                            try HostError.require(current[address] != nil, .superseded(query))
                            try HostError.require(clock.now.duration(to: deadline) > interval, .timedOut(query))
                            submitted.withLock { $0 = change }
                        }
                        return decision
                    }
                }
                switch decision {
                case .retry: continue
                case .unchanged(let value): return value
                case .request(let change, let read):
                    let signal = try HostError.require(before[address], or: .superseded(query))
                    let outcome = await Result { () async throws(HostError) in
                        _ = try await write(change, to: address, query)
                        return try await confirm(read, after: signal, at: address, using: claim, for: query, interval: interval, until: deadline, clock: clock)
                    }
                    await withTaskCancellationShield { await listeners.reconcile(claim, at: address) }
                    do throws(HostError) {
                        let value = try outcome.get()
                        try await listeners.require(claim, for: query)
                        try HostError.require(listeners.choices.withLock { $0[query] === replaced }, .superseded(query))
                        try HostError.checkCancellation()
                        try HostError.require(clock.now < deadline, .timedOut(query))
                        return value
                    } catch {
                        withTaskCancellationShield(operation: finalRead)
                        throw error
                    }
                }
            }
            throw .cancelled
        }
        @Sendable func work() async throws(HostError) -> Value {
            let result = await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated), isolation: nil) {
                await Result { () async throws(HostError) in
                    let target = try await mount(claim)
                    return switch target.route {
                    case let route?: try await listeners.routes.withLock(for: route) { () async throws(HostError) in try await perform(on: target) }
                    case nil: try await listeners.devices.withLock(for: target.uid) { () async throws(HostError) in try await perform(on: target) }
                    }
                }
            }
            interrupted.withLock { $0 = result.failure }
            return try result.get()
        }
        let outcome = await Result { () async throws(HostError) in
            try await Task.withDeadline(at: deadline, clock: clock, or: .timedOut(query)) { () async throws(HostError) in
                try await Task.race(work, against: { await replaced.outcome().map { _ in .failure(.superseded(query)) } })
            }
        }
        let retired = listeners.choices.withLock { choices in choices[query] === replaced ? choices.removeValue(forKey: query) : nil }
        let late = clock.now >= deadline ? HostError.timedOut(query) : nil
        let cleanup = await claim.finish()
        let change = submitted.withLock(\.self)
        let worker = interrupted.withLock(\.self)
        let race = outcome.failure
        let workerFailure = worker == .cancelled || worker == race ? nil : worker
        let competing = retired == nil && race != .superseded(query) && workerFailure != .superseded(query) ? HostError.superseded(query) : nil
        let cancelled = Task.isCancelled && race != .cancelled ? HostError.cancelled : nil
        let cause = HostError([workerFailure, race, competing, cancelled, race == late || workerFailure == late ? nil : late])
        switch (cause, cleanup, change, query) {
        case (nil, let cleanup?, let change?, .audioProperty(let uid, _, _)): throw .partialAudio(uid: uid, applied: [change], cause: cleanup)
        default: try HostError([cause, cleanup]).map { failure(change, $0) }?.raise()
        }
        return try outcome.get()
    }
}
