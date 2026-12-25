internal import AsyncAlgorithms
internal import CustomDump
internal import Synchronization
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AudioOutputTests {
    @Test(
        arguments: [
            ([.step(0.25), .step(0.25), .step(-0.125)], [.step(0.375)]), ([.step(0.25), .toggleMute, .step(0.5)], [.step(0.25), .toggleMute, .step(0.5)]), ([.step(0.25), .level(0.5)], [.level(0.5)]),
            ([.level(0.75), .step(0.5), .step(-0.25)], [.level(0.75)])
        ] as [([AudioOutput.Request], [AudioOutput.Request])]) func joinsRequestsThatWait(requests: [AudioOutput.Request], joined: [AudioOutput.Request])
    { expectNoDifference(requests.reduce([]) { queued, next in AudioOutput.Request.merging(queued, next) }, joined) }

    @Test(
        arguments: [
            (0.5, false, .step(0.75), [.volume(1), .muted(false)]), (0.25, false, .step(-0.5), [.volume(0), .muted(true)]), (0.25, nil, .level(0.5), [.volume(0.5)]), (nil, true, .step(0.5), []),
            (nil, true, .toggleMute, [.muted(false)]), (0.25, nil, .toggleMute, []), (0.25, false, .level(.nan), [])
        ] as [(Float?, Bool?, AudioOutput.Request, [AudioOutput.Change])]) func changesWhatTheDeviceHas(volume: Float?, isMuted: Bool?, request: AudioOutput.Request, changes: [AudioOutput.Change])
    { expectNoDifference(AudioOutput(id: 1, name: "Tests", volume: volume, isMuted: isMuted).changes(for: request), changes) }

    @Test func losesNoStepThatComesDuringASlowWrite() async {
        let performed = Mutex<[AudioOutput.Request]>([])
        let (requests, request) = AsyncStream<AudioOutput.Request>.makeStream()
        request.yield(.step(0.5))
        await AudioOutput.drain(requests) { next in
            let presses = performed.withLock { performed in
                performed.append(next)
                return performed.count == 1 ? 4 : 0
            }
            (0..<presses).forEach { _ in request.yield(.step(0.125)) }
            request.finish()
        }
        expectNoDifference(performed.withLock { performed in performed.reduce(0) { total, next in total + (next.amount ?? 0) } }, 1)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AudioOutput.Request {
    fileprivate var amount: Float? {
        switch self {
        case .step(let step): step
        case .level, .toggleMute: nil
        }
    }
}
