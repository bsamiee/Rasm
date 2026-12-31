internal import AppKit
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private let stored: [(text: String, pattern: Int?)] = [
    (#"{"actuationID":6,"duration":0.25,"flags":3,"intensity":0.5,"pattern":99}"#, 99), (#"{"actuationID":1,"duration":0.25,"flags":0,"intensity":1}"#, nil)
]

private let pulses: [(open: Int32, actuate: Int32, close: Int32, error: TrackpadError?, calls: [String])] = [
    (0, 0, 0, nil, ["open", "actuate", "close"]), (-2, 0, 0, .actuatorOpenFailed(-2), ["open"]), (0, 0, -4, .actuatorCloseFailed(-4), ["open", "actuate", "close"]),
    (0, -3, -4, .aggregate([.actuationFailed(-3), .actuatorCloseFailed(-4)]), ["open", "actuate", "close"])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct HapticTests {
    @Test(.timeLimit(.minutes(1))) func anUnavailableDeviceSchedulesOnlyTheFallbackThatWasRequested() async throws {
        let device = MultitouchDevice(id: 0)
        #expect(throws: TrackpadError.deviceNotFound(0)) { try device.actuate(.init(fallback: nil)) }
        let asked = Deferred<Void, Never>()
        let outcome = try device.actuate(.alignment) {
            asked.resolve()
            return false
        }
        expectNoDifference(outcome, .fallbackScheduled(after: .deviceNotFound(0)))
        try await asked.value()
    }

    @Test(arguments: stored) func aStoredPulseKeepsEveryFieldAndAPatternNobodyKnows(text: String, pattern: Int?) throws {
        let haptic = try JSONDecoder().decode(MultitouchDevice.Haptic.self, from: Data(text.utf8))
        expectNoDifference(haptic.fallback?.rawValue, pattern)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        expectNoDifference(String(decoding: try encoder.encode(haptic), as: UTF8.self), text)
    }

    @Test(arguments: pulses) func aPulseClosesWhatItOpenedAndKeepsEachFailure(open: Int32, actuate: Int32, close: Int32, error: TrackpadError?, calls: [String]) {
        let log = Recorded<String>()
        let answer = { (call: String, status: Int32) -> Int32 in
            log.append(call)
            return status
        }
        let outcome = Result { () throws(TrackpadError) in try MultitouchDevice.Haptic.play(open: { answer("open", open) }, actuate: { answer("actuate", actuate) }, close: { answer("close", close) })
        }
        let failure: TrackpadError? = if case .failure(let error) = outcome { error } else { nil }
        expectNoDifference(failure, error)
        expectNoDifference(log.elements, calls)
    }
}
