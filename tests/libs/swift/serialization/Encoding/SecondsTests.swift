internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Timing: Codable, Equatable {
    @Seconds var interval = Duration.milliseconds(33)
    @Seconds var limit: Duration? = nil
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SecondsTests {
    @Test(arguments: [(Duration.milliseconds(33), "0.033"), (.seconds(30), "30"), (.nanoseconds(1), "1e-09"), (.zero, "0")]) func aDurationIsWrittenAsSecondsAndReadBackExactly(
        duration: Duration, text: String
    ) throws {
        let encoded = try JSONEncoder().encode(Timing(interval: duration))
        expectNoDifference(try JSONDecoder().decode([String: Double?].self, from: encoded)["interval"], Double(text))
        expectNoDifference(try JSONDecoder().decode(Timing.self, from: encoded), Timing(interval: duration))
    }

    @Test(arguments: [
        (#"{"interval": 1.5}"#, Timing(interval: .milliseconds(1_500))), (#"{"interval": 1, "limit": null}"#, Timing(interval: .seconds(1))),
        (#"{"interval": 1, "limit": 2}"#, Timing(interval: .seconds(1), limit: .seconds(2))),
        (#"{"interval": 5e-10}"#, Timing(interval: .nanoseconds(1))),
        (#"{"interval": -5e-10}"#, Timing(interval: .nanoseconds(-1)))
    ]) private func aLimitMayBeLeftOut(text: String, expected: Timing) throws { expectNoDifference(try JSONDecoder().decode(Timing.self, from: Data(text.utf8)), expected) }

    @Test(arguments: [#"{"interval": 1e300}"#, #"{"interval": "soon"}"#, "{}"]) func whatIsNoNumberOfSecondsIsRefused(text: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Timing.self, from: Data(text.utf8)) }
    }
}
