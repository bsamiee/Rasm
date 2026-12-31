internal import Benchmark
internal import Foundation
internal import Testing

@testable internal import BenchmarkSupport

// --- [TESTS] ---------------------------------------------------------------------------

struct MeasurementTests {
    @Test(arguments: [nil, "timed"]) func acceptsNominalPower(mode: String?) {
        var lines: [String] = []
        let selection = BenchmarkSupport.Measurement.select(mode: mode, thermal: .nominal, lowPower: false) { lines.append($0) }
        #expect(selection == .timed)
        #expect(lines.isEmpty)
    }

    @Test(arguments: ["instructions", "counted"]) func countingSkipsPowerReadings(mode: String) {
        var readings: [String] = []
        func read<Value>(_ name: String, _ value: Value) -> Value {
            readings.append(name)
            return value
        }
        let selection = BenchmarkSupport.Measurement.select(mode: mode, thermal: read("thermal", .critical), lowPower: read("power", true)) { readings.append($0) }
        #expect(selection?.rawValue == mode)
        #expect(readings.isEmpty)
    }

    @Test func rejectsUnknownModeBeforeInspectingPower() async throws {
        let result = try await #require(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = BenchmarkSupport.Measurement.select(mode: "latency", thermal: .critical, lowPower: true) { _ in }
        }
        #expect(String(decoding: result.standardErrorContent, as: UTF8.self).contains("Unknown BENCHMARK_MODE \"latency\""))
    }

    @Test func selectsCostsAndUnitsForEachPhase() {
        let clock = BenchmarkMetric.custom("elapsed", useScalingFactor: false)
        let custom = BenchmarkSupport.Measurement.timed.configuration(timedBy: [clock], moving: [.timed])
        let host = BenchmarkSupport.Measurement.timed.configuration(timedBy: [], moving: [.timed])
        let counted = BenchmarkSupport.Measurement.counted.configuration(timedBy: [clock], moving: [.counted])
        let instructions = BenchmarkSupport.Measurement.instructions.configuration(timedBy: [clock], moving: [.instructions])
        #expect(custom.metrics == [clock])
        #expect(host.metrics == [.wallClock, .cpuTotal])
        #expect(counted.metrics == [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta])
        #expect(instructions.metrics == [.instructions])
        #expect([custom, host, counted, instructions].map(\.warmupIterations) == [3, 3, 3, 3])
        #expect([custom, host, counted, instructions].map(\.maxDuration) == [.seconds(10), .seconds(1), .milliseconds(100), .milliseconds(100)])
        #expect([custom, host, counted, instructions].map(\.maxIterations) == [240, 10_000, 10_000, 10_000])
    }
}
