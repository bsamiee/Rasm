internal import AsyncAlgorithms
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
        var listeners: [Int: (address: AudioHardware.Address, changed: @Sendable () -> Void)] = [:]
        var issued = 0
        var writes: [(objectID: AudioObjectID, word: UInt32)] = []
    }

    static let mode = AudioDevice.ListeningMode.address(on: 1)
    static let modes = AudioHardware.Address(0x6C73_6D73, of: 1)

    let missing = Deferred<Void, Never>()
    let removed: AsyncStream<AudioHardware.Address>
    private let removal: AsyncStream<AudioHardware.Address>.Continuation
    private let state: Mutex<State>

    init(_ uids: [AudioObjectID: String] = [1: "A"], volume: Float = 0.5, isMuted: Bool = false, adding words: [AudioHardware.Address: UInt32] = [:]) {
        let controls = uids.keys.flatMap { objectID -> [(AudioHardware.Address, UInt32)] in [(Self.volume(of: objectID), volume.bitPattern), (Self.mute(of: objectID), isMuted ? 1 : 0)] }
        let stated = Dictionary(uniqueKeysWithValues: controls + [(AudioDevice.Route.output.address, 1)]).merging(words) { _, stated in stated }
        state = Mutex(State(uids: uids, words: stated))
        (removed, removal) = AsyncStream<AudioHardware.Address>.makeStream()
    }

    var writes: [[UInt32]] { state.withLock { held in held.writes.map { write in [write.objectID, write.word] } } }
    var listening: Set<AudioHardware.Address> { state.withLock { held in Set(held.listeners.values.map(\.address)) } }

    static func volume(of objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(kAudioDevicePropertyVolumeScalar, of: objectID, .output) }
    static func mute(of objectID: AudioObjectID) -> AudioHardware.Address { AudioHardware.Address(kAudioDevicePropertyMute, of: objectID, .output) }

    func set(_ word: UInt32, at address: AudioHardware.Address) { change(address) { held in held.words[address] = word } }
    func connect(_ uid: String, as objectID: AudioObjectID) { change(.devices) { held in held.uids[objectID] = uid } }

    func system(applying apply: @escaping @Sendable (AudioHardware.Address, UInt32) async throws -> UInt32 = { _, word in word }) -> AudioSystem {
        AudioSystem(
            AudioHardware(
                contains: { address in self.state.withLock { held in address == .devices || held.words[address] != nil || self.isClass(address, in: held) } }, isSettable: { _ in true },
                read: { address in self.read(address) },
                write: { address, data in
                    let word = data.bytes.load(fromByteOffset: 0, as: UInt32.self)
                    self.state.withLock { held in held.writes.append((address.objectID, word)) }
                    let applied = try await apply(address, word)
                    self.set(applied, at: address)
                    return withUnsafeBytes(of: applied) { bytes in unsafe Data(bytes) }
                }, resolveProperty: { $0 }, dependencies: { _, _ in [] },
                listen: { address, _, changed in
                    let id = self.state.withLock { held in
                        held.issued += 1
                        held.listeners[held.issued] = (address, changed)
                        return held.issued
                    }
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
        let words = state.withLock { held in address == .devices ? held.uids.keys.sorted() : [held.words[address]].compactMap(\.self) }
        return words.withUnsafeBytes { bytes in unsafe Data(bytes) }
    }
}

extension AudioSystem {
    @discardableResult fileprivate func apply(_ request: AudioOutput.Request, to scope: Scope = .route(.output)) async throws(HostError) -> AudioOutput {
        try await adjust(scope) { output throws(HostError) in try output.adjusted(by: request) }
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
    { expectNoDifference(Result { () throws(HostError) in try current.adjusted(by: request) }, wanted) }

    @Test(arguments: [(0.875, [0.25, -0.125]), (0.125, [-0.25, 0.125])] as [(Float, [Float])]) func aStepBackStartsFromTheLimitReached(volume: Float, steps: [Float]) throws {
        expectNoDifference(try steps.reduce(output(volume, muted: nil)) { output, step in try output.adjusted(by: .step(step)) }.volume, volume)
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
        let system = audio.system { address, word in
            (address == FakeAudio.volume(of: 1) ? audio : nil)?.set(2, at: AudioDevice.Route.output.address)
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

    // --- [LISTENING_MODES]

    @Test(
        arguments: [
            (0, [], 0), (1, [.noiseCancellation], 0), (2, [.transparency], 0), (4, [.adaptive], 0), (7, [.noiseCancellation, .transparency, .adaptive], 0), (8, [], 8), (9, [.noiseCancellation], 8)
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
            let clock = HeldClock { duration in
                switch duration {
                case .milliseconds(20): return
                default: try await Task.waitForCancellation()
                }
            }
            func request(_ mode: AudioDevice.ListeningMode) async throws(HostError) -> [AudioDevice.ListeningMode] {
                let change = try await system.setListeningMode(mode, on: device, confirmingFor: .milliseconds(20), until: clock.now.advanced(by: .seconds(5)), clock: clock)
                return [change.previous, change.current]
            }
            let changed = try await request(.adaptive)
            let repeated = try await request(.adaptive)
            expectNoDifference([changed, repeated], [[.noiseCancellation, .adaptive], [.adaptive, .adaptive]])
            await #expect(throws: HostError.unsupported(device.target.query(FakeAudio.mode))) { try await request(.off) }
            expectNoDifference(audio.writes, [[1, 4]])
        }

        @Test(arguments: [Duration.milliseconds(49), .milliseconds(50)]) func aModeNeedsTimeToSettleBeforeItsDeadline(remaining: Duration) async {
            let clock = HeldClock.stopped
            await #expect(throws: HostError.timedOut(device.target.query(FakeAudio.mode))) {
                try await system.setListeningMode(.adaptive, on: device, confirmingFor: .milliseconds(50), until: clock.now.advanced(by: remaining), clock: clock)
            }
            #expect(audio.writes.isEmpty)
            #expect(audio.listening.isEmpty)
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
            let clock = HeldClock { [audio] duration in
                (duration == .milliseconds(20) ? audio : nil)?.set(2, at: FakeAudio.mode)
                try await Task.waitForCancellation()
            }
            let strayed = await #expect(throws: HostError.self) {
                try await system.setListeningMode(.adaptive, on: device, confirmingFor: .milliseconds(20), until: clock.now.advanced(by: .seconds(5)), clock: clock)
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
            let opening = await outputs.next(isolation: #isolation)
            audio.set(Float(0.75).bitPattern, at: FakeAudio.volume(of: 1))
            let raised = await outputs.next(isolation: #isolation)
            audio.set(2, at: AudioDevice.Route.output.address)
            let replaced = await outputs.next(isolation: #isolation)
            let other = AudioOutput(id: 2, uid: "B", name: "Headphones", volume: 0.5, isMuted: false)
            expectNoDifference([opening, raised, replaced], [.success(output(0.5, muted: false)), .success(output(0.75, muted: false)), .success(other)])
            let installed = audio.listening
            expectNoDifference([1, 2].map { objectID in installed.contains(FakeAudio.volume(of: objectID)) }, [false, true])
        }
        #expect(await audio.removed.contains { _ in audio.listening.isEmpty })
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
