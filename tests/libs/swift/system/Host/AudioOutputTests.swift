internal import AsyncAlgorithms
internal import CDarwin.CoreAudio
internal import CasePathsCore
internal import Concurrency
internal import CoreAudio
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private let headphones = AudioSystem.Scope.device(AudioSystem.Target(uid: "A", objectID: 1))

private final class FakeAudio: Sendable {
    private struct State: Sendable {
        var uids: [AudioObjectID: String]
        var words: [AudioHardware.Address: UInt32]
        var listeners: [UUID: (address: AudioHardware.Address, changed: @Sendable () -> Void)] = [:]
        var writes: [(objectID: AudioObjectID, word: UInt32)] = []
        var truncated: Set<AudioHardware.Address> = []
        var reads = 0
    }

    static let mode = AudioHardware.Address(kAudioDevicePropertyListeningMode, of: 1)
    static let modes = AudioHardware.Address(kAudioDevicePropertyListeningModeCapabilities, of: 1)

    let missing = Deferred<Void, Never>()
    let removed: AsyncStream<AudioHardware.Address>
    private let removal: AsyncStream<AudioHardware.Address>.Continuation
    private let ignored: Set<AudioHardware.Address>
    private let state: Mutex<State>

    init(
        _ uids: [AudioObjectID: String] = [1: "A"], volume: Float = 0.5, isMuted: Bool = false, adding words: [AudioHardware.Address: UInt32] = [:],
        ignoringWritesTo ignored: Set<AudioHardware.Address> = []
    ) {
        self.ignored = ignored
        let controls = uids.keys.flatMap { objectID -> [(AudioHardware.Address, UInt32)] in [(Self.volume(of: objectID), volume.bitPattern), (Self.mute(of: objectID), isMuted ? 1 : 0)] }
        let stated = Dictionary(uniqueKeysWithValues: controls + [(AudioDevice.Route.output.address, 1)]).merging(words) { _, stated in stated }
        state = Mutex(State(uids: uids, words: stated))
        (removed, removal) = AsyncStream<AudioHardware.Address>.makeStream()
    }

    var writes: [[UInt32]] { state.withLock { held in held.writes.map { write in [write.objectID, write.word] } } }
    var reads: Int { state.withLock(\.reads) }
    var listeners: [AudioHardware.Address: Int] { state.withLock { held in Dictionary(grouping: held.listeners.values, by: \.address).mapValues(\.count) } }
    var listening: Set<AudioHardware.Address> { Set(listeners.keys) }

    static func volume(of objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: objectID, .output) }
    static func mute(of objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(kAudioDevicePropertyMute, of: objectID, .output) }

    func set(_ word: UInt32, at address: AudioHardware.Address) { change(address) { held in held.words[address] = word } }
    func remove(_ address: AudioHardware.Address) { change(address) { held in held.words[address] = nil } }
    func truncate(_ address: AudioHardware.Address) { change(address) { held in held.truncated.insert(address) } }
    func connect(_ uid: String, as objectID: AudioObjectID) { change(.devices) { held in held.uids[objectID] = uid } }

    func system(applying apply: @escaping @Sendable (AudioHardware.Address, UInt32) async throws -> UInt32 = { _, word in word }) -> AudioSystem {
        AudioSystem(
            AudioHardware(
                contains: { address in self.state.withLock { held in address == .devices || held.words[address] != nil || self.isClass(address, in: held) } }, isSettable: { _ in true }, read: read,
                write: { address, data in
                    let word = data.bytes.load(fromByteOffset: 0, as: UInt32.self)
                    self.state.withLock { held in held.writes.append((address.objectID, word)) }
                    let applied = try await apply(address, word)
                    Set([address]).subtracting(self.ignored).forEach { address in self.set(applied, at: address) }
                    return withUnsafeBytes(of: applied) { bytes in unsafe Data(bytes) }
                }, resolveProperty: { $0 }, dependencies: { _, _ in [] },
                listen: { address, _, changed in
                    let id = UUID()
                    self.state.withLock { held in held.listeners[id] = (address, changed) }
                    return {
                        self.state.withLock { held in held.listeners[id] = nil }
                        self.removal.yield(address)
                    }
                },
                resolve: { uid in
                    switch self.state.withLock({ held in held.uids.first { device in device.value == uid }?.key }) {
                    case let objectID?: return objectID
                    case nil:
                        self.missing.resolve()
                        return nil
                    }
                }, identify: { objectID throws(HostError) in (try self.uid(of: objectID), "Headphones") }, channels: { _, direction in direction == .output ? [1] : [] },
                describe: { objectID, controls throws(HostError) in
                    AudioDevice(
                        objectID: objectID, uid: try self.uid(of: objectID), name: "Headphones", modelUID: "", transportType: kAudioDeviceTransportTypeBluetooth, isAlive: true, isHidden: false,
                        controls: controls, channelCounts: [.output: .success(2)], eligibility: [.output: .success(true)])
                }))
    }

    private func change(_ address: AudioHardware.Address, _ edit: (inout State) -> Void) {
        state.withLock { held in
            edit(&held)
            return held.listeners.values.filter { listener in listener.address == address }
        }.forEach { listener in listener.changed() }
    }

    private func isClass(_ address: AudioHardware.Address, in held: State) -> Bool { held.uids.keys.contains { objectID in address == AudioHardware.Address(kAudioObjectPropertyClass, of: objectID) } }

    private func uid(of objectID: AudioObjectID) throws(HostError) -> String {
        try HostError.require(state.withLock { held in held.uids[objectID] }, or: .audio(.audioDevices, AudioStatus(kAudioHardwareBadObjectError)))
    }

    private func read(_ address: AudioHardware.Address) -> Data {
        let (words, isTruncated) = state.withLock { held in
            held.reads += 1
            return (address == .devices ? held.uids.keys.sorted() : [held.words[address]].compactMap(\.self), held.truncated.contains(address))
        }
        return words.withUnsafeBytes { bytes in unsafe Data(bytes) }.dropLast(isTruncated ? 1 : 0)
    }
}

private func output(_ volume: Float?, muted isMuted: Bool?) -> AudioOutput { AudioOutput(id: 1, uid: "A", name: "Headphones", volume: volume, isMuted: isMuted) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AudioOutputTests {

    // --- [REQUESTS]

    @Test(
        arguments: [
            (output(0.5, muted: false), .step(0.75), .success(output(1, muted: false))), (output(0.25, muted: false), .step(-0.5), .success(output(0, muted: true))),
            (output(0.25, muted: nil), .level(0.5), .success(output(0.5, muted: nil))), (output(nil, muted: true), .step(0.5), .failure(.unsupported(.audioOutput))),
            (output(nil, muted: true), .toggleMute, .success(output(nil, muted: false))), (output(0.25, muted: nil), .toggleMute, .failure(.unsupported(.audioOutput))),
            (output(nil, muted: false), .setMuted(true), .success(output(nil, muted: true)))
        ] as [(AudioOutput, AudioOutput.Request, Result<AudioOutput, HostError>)]) func asksForWhatTheDeviceHas(
            current: AudioOutput, request: AudioOutput.Request, wanted: Result<AudioOutput, HostError>
        )
    {
        let result = Result { () throws(HostError) in
            let levels = try request.applying(to: current.volume, muted: current.isMuted)
            return output(levels.volume, muted: levels.isMuted)
        }
        expectNoDifference(result, wanted)
    }

    @Test(arguments: [(0.875, [0.25, -0.125]), (0.125, [-0.25, 0.125])] as [(Float, [Float])]) func aStepBackStartsFromTheLimitReached(volume: Float, steps: [Float]) throws {
        let final = try steps.reduce(Optional(volume)) { level, step in try AudioOutput.Request.step(step).applying(to: level, muted: nil).volume }
        expectNoDifference(final, volume)
    }

    @Test func eachPressStartsFromThePreviousWriteReadBackFromTheDevice() async {
        let audio = FakeAudio(volume: 0.25)
        let system = audio.system { _, word in word == Float(0.5).bitPattern ? Float(0.625).bitPattern : word }
        let presses: [AudioOutput.Request] = [.step(0.25), .step(0.125), .step(0.125), .step(-0.125)]
        await AudioOutput.apply(presses.async, through: system) { failure in Issue.record(failure) }
        expectNoDifference(audio.writes, [0.5, 0.75, 0.875, 0.75].map { level in [1, Float(level).bitPattern] })
    }

    @Test func reportsARequestThatIsNoNumberAndAppliesItsNeighbor() async {
        let audio = FakeAudio()
        let failures = Recorded<HostError>()
        await AudioOutput.apply([.level(0.25), .step(.nan), .level(.infinity)].async, through: audio.system(), onFailure: failures.append)
        expectNoDifference(audio.writes, [[1, Float(0.25).bitPattern]])
        expectNoDifference(failures.elements.map { failure in failure[case: \.outOfRange]?.1.isFinite }, [false, false])
    }

    @Test func aStepStartsFromTheLevelTheDeviceSettledOn() async throws {
        let audio = FakeAudio()
        let system = audio.system { _, word in Float(bitPattern: word) == 0.51 ? Float(0.5).bitPattern : word }
        let settled = try await system.apply(.level(0.51), to: headphones)
        let stepped = try await system.apply(.step(0.125), to: headphones)
        expectNoDifference([settled.volume, stepped.volume], [0.5, 0.625])
    }

    @Test func aDefaultReplacedMidwayKeepsWhatWasAppliedAndTakesTheNextRequest() async throws {
        let audio = FakeAudio([1: "A", 2: "B"], isMuted: true)
        let changes: [AudioHardware.Address: @Sendable () -> Void] = [FakeAudio.volume(of: 1): { audio.set(2, at: AudioDevice.Route.output.address) }]
        let system = audio.system { address, word in
            changes[address]?()
            return word
        }
        await #expect(throws: HostError.partialAudio(uid: "A", applied: [.volume(0.75)], cause: .superseded(.audioRoute(.output)))) { try await system.apply(.level(0.75)) }
        try await system.apply(.setMuted(false))
        expectNoDifference(audio.writes, [[1, Float(0.75).bitPattern], [2, 0]])
    }

    @Test func aMuteTheDeviceDidNotTakeCarriesItsReading() async throws {
        let system = FakeAudio().system { _, _ in 0 }
        let refused = await #expect(throws: HostError.self) { try await system.apply(.setMuted(true), to: headphones) }
        let unconfirmed = try #require(refused?[case: \.unconfirmedAudio])
        expectNoDifference(unconfirmed.attempted, .muted(true))
        expectNoDifference(unconfirmed.readBack, .success(.muted(false)))
        #expect(unconfirmed.cause.is(\.readBack))
    }

    // --- [EDITS]

    @Test func anEditPutsBackEachValueItChanged() async throws {
        let system = FakeAudio().system()
        let edit = try await system.beginEdit(on: system.output(1))
        let silenced = try await edit.apply(.level(0))
        expectNoDifference(silenced.isMuted, true)
        try await edit.restore()
        let restored = try system.output(1)
        expectNoDifference(restored.volume, 0.5)
        expectNoDifference(restored.isMuted, false)
    }

    @Test func anEditOvertakenByAnotherChangeRestoresNothing() async throws {
        let audio = FakeAudio()
        let system = audio.system()
        let edit = try await system.beginEdit(on: system.output(1))
        _ = try await edit.apply(.level(0.75))
        audio.set(Float(0.25).bitPattern, at: FakeAudio.volume(of: 1))
        await #expect(throws: HostError.superseded(.audioOutput)) { try await edit.restore() }
        expectNoDifference(try system.output(1).volume, 0.25)
    }

    // --- [SELECTION]

    private let clock = HeldClock.stopped
    private var deadline: HeldClock.Instant { clock.now.advanced(by: .seconds(5)) }

    @Test func aSelectionWaitsForItsDeviceAndEndsOnceItIsTheDefault() async throws {
        let audio = FakeAudio()
        let system = audio.system()
        async let selected = system.select("B", for: .output, until: deadline, clock: clock)
        try await audio.missing.value()
        audio.connect("B", as: 2)
        let device = try await selected
        expectNoDifference(device.objectID, 2)
        expectNoDifference(audio.writes, [[AudioDevice.Route.output.address.objectID, 2]])
    }

    @Test func aLaterSelectionReplacesTheOneStillWaiting() async throws {
        let audio = FakeAudio([1: "A", 2: "B"])
        let system = audio.system()
        async let waiting = Result { () async throws(HostError) in try await system.select("missing", for: .output, until: deadline, clock: clock).uid }
        try await audio.missing.value()
        let device = try await system.select("B", for: .output, until: deadline, clock: clock)
        let replaced = await waiting
        expectNoDifference(device.uid, "B")
        expectNoDifference(replaced, .failure(.selection(route: .output, uid: "missing", submitted: false, last: nil, cause: .superseded(.audioRoute(.output)))))
    }

    @Test func aSelectionWithoutTimeLeavesTheOneStillWaiting() async throws {
        let audio = FakeAudio()
        let system = audio.system()
        async let waiting = Result { () async throws(HostError) in try await system.select("B", for: .output, until: deadline, clock: clock).objectID }
        try await audio.missing.value()
        await #expect(throws: HostError.timedOut(.audioRoute(.output))) { try await system.select("A", for: .output, until: clock.now, clock: clock) }
        audio.connect("B", as: 2)
        let selected = await waiting
        expectNoDifference(selected, .success(2))
    }

    @Test func aRefusedSelectionKeepsItsRefusalBesideTheDeviceInUse() async {
        let system = FakeAudio([1: "A", 2: "B"]).system { _, _ in throw AudioHardwareError(kAudioHardwareIllegalOperationError) }
        let refusal = HostError.selection(route: .output, uid: "B", submitted: true, last: .success("A"), cause: .audio(.audioRoute(.output), AudioStatus(kAudioHardwareIllegalOperationError)))
        await #expect(throws: refusal) { try await system.select("B", for: .output, until: deadline, clock: clock) }
        await #expect(throws: HostError.timedOut(.audioRoute(.output))) { try await system.select("B", for: .output, until: clock.now, clock: clock) }
    }

    // --- [KEPT_ROUTES]

    @Test func aKeptRouteReturnsToItsDeviceEachTimeItStrays() async throws {
        let audio = FakeAudio([1: "A", 2: "B"])
        let system = audio.system()
        let (results, result) = AsyncStream<Result<AudioDevice, HostError>>.makeStream()
        async let _ = system.keep(["B", "A"], on: .output, within: .seconds(5), clock: clock) { kept in result.yield(kept) }
        var changes = results.makeAsyncIterator()
        let opening = try await changes.requireNext()
        audio.set(1, at: AudioDevice.Route.output.address)
        let returned = try await changes.requireNext()
        expectNoDifference([opening.map(\.uid), returned.map(\.uid)], [.success("B"), .success("B")])
        expectNoDifference(audio.writes.map(\.last), [2, 2])
    }

    @Test func aFallbackHoldsTheRouteUntilThePreferredDeviceArrives() async throws {
        let audio = FakeAudio([1: "A", 2: "B"])
        let system = audio.system()
        let (results, result) = AsyncStream<Result<AudioDevice, HostError>>.makeStream()
        async let _ = system.keep(["C", "B"], on: .output, within: .seconds(5), clock: clock) { kept in result.yield(kept) }
        var changes = results.makeAsyncIterator()
        let held = try await changes.requireNext()
        audio.connect("C", as: 3)
        let arrived = try await changes.requireNext()
        expectNoDifference([held.map(\.uid), arrived.map(\.uid)], [.success("B"), .success("C")])
        expectNoDifference(audio.writes.map(\.last), [2, 3])
    }

    @Test func aRefusedReturnIsToldOnceAndTriedAgainAtTheNextStray() async throws {
        let audio = FakeAudio([1: "A", 2: "B", 3: "C"])
        let system = audio.system { _, _ in throw AudioHardwareError(kAudioHardwareIllegalOperationError) }
        let (results, result) = AsyncStream<Result<AudioDevice, HostError>>.makeStream()
        async let _ = system.keep(["B"], on: .output, within: .seconds(5), clock: clock) { kept in result.yield(kept) }
        var changes = results.makeAsyncIterator()
        let first = try await changes.requireNext()
        audio.set(3, at: AudioDevice.Route.output.address)
        let second = try await changes.requireNext()
        let cause = HostError.audio(.audioRoute(.output), AudioStatus(kAudioHardwareIllegalOperationError))
        let refusals = ["A", "C"].map { last in Result<AudioDevice, HostError>.failure(.selection(route: .output, uid: "B", submitted: true, last: .success(last), cause: cause)) }
        expectNoDifference([first, second], refusals)
        expectNoDifference(audio.writes.map(\.last), [2, 2])
    }

    // --- [LISTENING_MODES]

    @Test(
        arguments: [
            (0, [], 0), (1, [.off, .noiseCancellation], 0), (2, [.off, .transparency], 0), (4, [.off, .adaptive], 0), (7, [.off, .noiseCancellation, .transparency, .adaptive], 0), (8, [], 8),
            (9, [.off, .noiseCancellation], 8)
        ] as [(UInt32, Set<AudioDevice.ListeningMode>, UInt32)]) func readsEachModeAMaskAdvertises(mask: UInt32, modes: Set<AudioDevice.ListeningMode>, unknown: UInt32) throws
    {
        let capabilities = AudioDevice.Listening.Capabilities(mask: mask)
        expectNoDifference(capabilities.advertised, modes)
        expectNoDifference(capabilities.unknownBits, unknown)
        expectNoDifference(try AudioDevice.Listening(current: .success(.adaptive), capabilities: .success(capabilities), isSettable: .success(true)).requestableModes, modes.subtracting([.adaptive]))
        expectNoDifference(try AudioDevice.Listening(current: .success(.off), capabilities: .success(capabilities), isSettable: .success(false)).requestableModes, [])
    }

    struct ListeningModes {
        private let audio: FakeAudio
        private let system: AudioSystem
        private let device: AudioDevice

        init() throws {
            audio = FakeAudio(adding: [FakeAudio.mode: 2, FakeAudio.modes: 7])
            system = audio.system()
            let devices = try system.allDevices()
            device = try #require(devices.first)
        }

        @Test func aModeSettlesForItsIntervalAndIsNotSentAgain() async throws {
            let interval = Duration.milliseconds(20)
            let clock = HeldClock.passing([interval])
            func request(_ mode: AudioDevice.ListeningMode) async throws(HostError) -> [AudioDevice.ListeningMode] {
                let change = try await system.setListeningMode(mode, on: device, confirmingFor: interval, until: clock.now.advanced(by: .seconds(5)), clock: clock)
                return [change.previous, change.current]
            }
            let changed = try await request(.adaptive)
            let repeated = try await request(.adaptive)
            let ended = try await request(.off)
            expectNoDifference([changed, repeated, ended], [[.noiseCancellation, .adaptive], [.adaptive, .adaptive], [.adaptive, .off]])
            expectNoDifference(audio.writes, [[1, 4], [1, 1]])
        }

        @Test func aModeOutsideItsMaskReachesNoDevice() async {
            let clock = HeldClock.stopped
            audio.set(3, at: FakeAudio.modes)
            await #expect(throws: HostError.unsupported(device.target.query(FakeAudio.modes))) {
                try await system.setListeningMode(.adaptive, on: device, confirmingFor: .milliseconds(20), until: clock.now.advanced(by: .seconds(5)), clock: clock)
            }
            #expect(audio.writes.isEmpty)
        }

        @Test(arguments: [Duration.milliseconds(49), .milliseconds(50)]) func aModeNeedsTimeToSettleBeforeItsDeadline(remaining: Duration) async {
            let clock = HeldClock.stopped
            await #expect(throws: HostError.timedOut(device.target.query(FakeAudio.mode))) {
                try await system.setListeningMode(.adaptive, on: device, confirmingFor: .milliseconds(50), until: clock.now.advanced(by: remaining), clock: clock)
            }
            #expect(audio.writes.isEmpty)
            #expect(audio.listening.isEmpty)
        }

        @Test func aWriteTheDeviceIgnoresTimesOutBesideTheModeItKept() async throws {
            let submitted = Deferred<Void, Never>()
            let audio = FakeAudio(adding: [FakeAudio.mode: 2, FakeAudio.modes: 7], ignoringWritesTo: [FakeAudio.mode])
            let system = audio.system { _, word in
                submitted.resolve()
                return word
            }
            let device = try #require(try system.allDevices().first)
            let clock = HeldClock { _ in _ = await submitted.outcome() }
            let ignored = await #expect(throws: HostError.self) {
                try await system.setListeningMode(.adaptive, on: device, confirmingFor: .milliseconds(20), until: clock.now.advanced(by: .seconds(5)), clock: clock)
            }
            let unconfirmed = try #require(ignored?[case: \.unconfirmedAudio])
            expectNoDifference(unconfirmed.readBack, .success(.listeningMode(.noiseCancellation)))
            #expect(unconfirmed.cause.errors.contains(.timedOut(device.target.query(FakeAudio.mode))))
        }

        @Test func aRefusalStaysARefusalThoughTheModeWasTaken() async throws {
            let refusing = audio.system { [audio] address, word in
                audio.set(word, at: address)
                throw AudioHardwareError(kAudioHardwareIllegalOperationError)
            }
            let clock = HeldClock.stopped
            let refused = await #expect(throws: HostError.self) {
                try await refusing.setListeningMode(.adaptive, on: device, confirmingFor: .milliseconds(20), until: clock.now.advanced(by: .seconds(5)), clock: clock)
            }
            let unconfirmed = try #require(refused?[case: \.unconfirmedAudio])
            expectNoDifference(unconfirmed.readBack, .success(.listeningMode(.adaptive)))
            expectNoDifference(unconfirmed.cause, .audio(device.target.query(FakeAudio.mode), AudioStatus(kAudioHardwareIllegalOperationError)))
        }

        @Test func aTruncatedModeLeavesItsMaskReadable() throws {
            audio.truncate(FakeAudio.mode)
            let listening = try #require(try system.listening(on: device))
            expectNoDifference(listening.issues, [.size(device.target.query(FakeAudio.mode), expected: 4, read: 3)])
            expectNoDifference(try listening.capabilities?.get().advertised, [.off, .noiseCancellation, .transparency, .adaptive])
        }

        @Test func aMaskThatLeavesTakesItsModesWithIt() async throws {
            var changes = system.observations(of: .devices, reading: .listening(device)) { [device] system throws(HostError) in try system.listening(on: device) }.makeAsyncIterator()
            let opening = try await changes.requireNext().get()
            audio.remove(FakeAudio.modes)
            let withdrawn = try await changes.requireNext().get()
            expectNoDifference([opening?.current, withdrawn?.current], [.success(.noiseCancellation), .success(.noiseCancellation)])
            expectNoDifference([opening?.capabilities != nil, withdrawn?.capabilities != nil], [true, false])
        }

        @Test func aServiceRestartRetiresADeviceThoughItsNumberReturns() async throws {
            var outputs = system.outputChanges().makeAsyncIterator()
            _ = try await outputs.requireNext()
            audio.set(1, at: .restarts)
            #expect(throws: HostError.superseded(.audioDevices)) { try system.listening(on: device) }
            let returned = try #require(try system.allDevices().first)
            expectNoDifference(returned.objectID, device.objectID)
            expectNoDifference(try system.listening(on: returned)?.current, .success(.noiseCancellation))
            extendLifetime(outputs)
        }

        @Test func aReusedHardwareIdentifierDoesNotRetargetAPreviousSelection() throws {
            audio.connect("B", as: 1)
            #expect(throws: HostError.absent(.audioDevices)) { try system.listening(on: device) }
            let replacement = try #require(try system.allDevices().first)
            expectNoDifference(replacement.uid, "B")
            expectNoDifference(try system.listening(on: replacement)?.current, .success(.noiseCancellation))
            #expect(audio.writes.isEmpty)
        }

        @Test func aModeThatStraysWithinItsIntervalIsUnconfirmed() async throws {
            let interval = Duration.milliseconds(20)
            let changes: [Duration: @Sendable () -> Void] = [interval: { [audio] in audio.set(2, at: FakeAudio.mode) }]
            let clock = HeldClock { duration in
                changes[duration]?()
                try await Task.waitForCancellation()
            }
            let strayed = await #expect(throws: HostError.self) {
                try await system.setListeningMode(.adaptive, on: device, confirmingFor: interval, until: clock.now.advanced(by: .seconds(5)), clock: clock)
            }
            let unconfirmed = try #require(strayed?[case: \.unconfirmedAudio])
            expectNoDifference(unconfirmed.readBack, .success(.listeningMode(.noiseCancellation)))
            #expect(unconfirmed.cause.is(\.superseded))
        }
    }

    // --- [READINGS]

    @Test func followsTheOutputInUseAndRemovesEveryListenerWithItsReader() async throws {
        let audio = FakeAudio([1: "A", 2: "B"])
        let system = audio.system()
        do {
            var outputs = system.outputChanges().makeAsyncIterator()
            let opening = try await outputs.requireNext()
            audio.set(Float(0.75).bitPattern, at: FakeAudio.volume(of: 1))
            let raised = try await outputs.requireNext()
            audio.set(2, at: AudioDevice.Route.output.address)
            let replaced = try await outputs.requireNext()
            let other = AudioOutput(id: 2, uid: "B", name: "Headphones", volume: 0.5, isMuted: false)
            expectNoDifference([opening, raised, replaced], [.success(output(0.5, muted: false)), .success(output(0.75, muted: false)), .success(other)])
            let installed = audio.listening
            expectNoDifference([1, 2].map { objectID in installed.contains(FakeAudio.volume(of: objectID)) }, [false, true])
        }
        #expect(await audio.removed.contains { _ in audio.listening.isEmpty })
    }

    @Test func twoReadersShareEachListenerAndBothSeeAWrite() async throws {
        func both(_ volume: Float) -> [Result<AudioOutput?, HostError>] { Array(repeating: .success(output(volume, muted: false)), count: 2) }
        let audio = FakeAudio()
        let system = audio.system()
        var (first, second) = (system.outputChanges().makeAsyncIterator(), system.outputChanges().makeAsyncIterator())
        let openings = [try await first.requireNext(), try await second.requireNext()]
        expectNoDifference(audio.listeners.filter { _, count in count != 1 }, [:])
        _ = try await system.apply(.level(0.75), to: headphones)
        let changes = [try await first.requireNext(), try await second.requireNext()]
        expectNoDifference([openings, changes], [both(0.5), both(0.75)])
    }

    @Test func aSecondReaderOfAnOutputCostsNoSecondReading() async throws {
        func reads(ofReaders count: Int) async throws -> Int {
            let audio = FakeAudio()
            let system = audio.system()
            let (openings, opening) = AsyncStream<Void>.makeStream()
            return try await withThrowingTaskGroup(of: Void.self, returning: Int.self) { group in
                (0..<count).forEach { _ in
                    group.addTask {
                        var outputs = system.outputChanges().makeAsyncIterator()
                        _ = try await outputs.requireNext()
                        opening.yield()
                        _ = try await outputs.requireNext()
                    }
                }
                await openings.prefix(count).forEach { _ in }
                let before = audio.reads
                audio.set(Float(0.75).bitPattern, at: FakeAudio.volume(of: 1))
                try await group.waitForAll()
                return audio.reads - before
            }
        }
        let (one, two) = (try await reads(ofReaders: 1), try await reads(ofReaders: 2))
        #expect(one > 0)
        expectNoDifference(two, one)
    }

    @Test func aDeviceTakesOneWriteAtATime() async throws {
        let active = Mutex((current: 0, peak: 0))
        let system = FakeAudio().system { _, word in
            active.withLock { held in held = (held.current + 1, max(held.peak, held.current + 1)) }
            await Task.yield()
            active.withLock { held in held.current -= 1 }
            return word
        }
        async let quiet = system.apply(.level(0.25), to: headphones)
        async let loud = system.apply(.level(0.75), to: headphones)
        _ = try await (quiet, loud)
        expectNoDifference(active.withLock(\.peak), 1)
    }

    @Test(arguments: [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB]) func anAudioTransportAloneDoesNotEstablishAPairing(transport: UInt32) {
        let device = AudioDevice(objectID: 1, uid: "A", name: "Headset", modelUID: "", transportType: transport, isAlive: true, isHidden: false, channelCounts: [:], eligibility: [:])
        let accessory = Accessory(.audio(device))
        #expect(accessory.isAvailable == true)
        #expect(accessory.isPaired == nil)
        #expect(accessory.isConnected == nil)
        expectNoDifference(accessory.transports, transport == kAudioDeviceTransportTypeUSB ? [.usb] : transport == kAudioDeviceTransportTypeBluetooth ? [.bluetooth] : [.bluetoothLE])
    }

    @Test func anInputIsMutedByItsOwnControlAndNotByItsOutput() {
        func control(_ direction: AudioHardwareDirection, muted isMuted: Bool) -> AudioDevice.Control {
            AudioDevice.Control(direction: direction, element: 0, volume: nil, volumeDecibelRange: nil, isMuted: .success(isMuted), canSetVolume: nil, canSetMute: nil)
        }
        func device(_ controls: Result<[AudioDevice.Control], HostError>) -> AudioDevice {
            AudioDevice(
                objectID: 1, uid: "A", name: "Headset", modelUID: "", transportType: kAudioDeviceTransportTypeUSB, isAlive: true, isHidden: false, controls: controls, channelCounts: [:],
                eligibility: [:])
        }
        let refused = HostError.absent(.audioDevices)
        let readings = [device(.success([control(.output, muted: true), control(.input, muted: false)])), device(.success([control(.output, muted: true)])), device(.failure(refused))]
        expectNoDifference(readings.map(\.isInputMuted), [.success(false), nil, .failure(refused)])
    }

    @Test func theEndpointSurvivesAnIndependentListeningFailure() {
        let device = AudioDevice(
            objectID: 1, uid: "A", name: "Headset", modelUID: "", transportType: kAudioDeviceTransportTypeBluetooth, isAlive: true, isHidden: false, channelCounts: [:], eligibility: [:])
        let link = BluetoothDevice(id: "04-00-00-00-00-01", name: "Headset", isConnected: true)
        let failure = HostError.absent(.audioDevices)
        let accessory = Accessory(endpoint: device, pairing: link, listening: .failure(failure), placement: .success(nil))
        expectNoDifference(accessory.endpoint, device)
        expectNoDifference(accessory.address, link.address)
        expectNoDifference(accessory.issues, [failure])
        #expect(accessory.isConnected == true)
        #expect(accessory.listening == nil)
    }

    @Test func leavesOutAProcessGoneFromTheListAndReportsOneStillThere() throws {
        let lists = Mutex([[UInt32(1), 2], [1], [1, 2], [1, 2]][...])
        let hardware = AudioHardware(
            contains: { _ in true }, read: { _ in lists.withLock { lists in lists.popFirst() ?? [] }.withUnsafeBytes { bytes in unsafe Data(bytes) } },
            process: { objectID throws(HostError) in
                switch objectID {
                case 1: AudioProcess(id: 7, bundleIdentifier: nil, isRecording: true, isPlaying: false)
                default: throw .audio(.audioProcesses, AudioStatus(kAudioHardwareBadObjectError))
                }
            })
        let system = AudioSystem(hardware)
        expectNoDifference(try system.processes().map(\.id), [7])
        #expect(throws: HostError.audio(.audioProcesses, AudioStatus(kAudioHardwareBadObjectError))) { try system.processes() }
    }
}
