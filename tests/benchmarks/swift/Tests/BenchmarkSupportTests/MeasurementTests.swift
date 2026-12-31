internal import Benchmark
internal import Foundation
internal import Testing

@testable internal import BenchmarkSupport

// --- [TESTS] ---------------------------------------------------------------------------

struct MeasurementTests {
    @Test(arguments: [nil, "timed"]) func acceptsNominalPower(mode: String?) {
        var lines: [String] = []
        let selection = BenchmarkSupport.Measurement.select(mode: mode, thermal: .nominal, lowPower: false) { lines.append($0) }
        let expected: BenchmarkSupport.Measurement? = .timed
        #expect(selection == expected)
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
        let phases: [(configuration: Benchmark.Configuration, metrics: [BenchmarkMetric], duration: Duration, iterations: Int)] = [
            (custom, [clock], .seconds(10), 240), (host, [.wallClock, .cpuTotal], .seconds(1), 10_000),
            (counted, [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta], .milliseconds(100), 10_000),
            (instructions, [.instructions], .milliseconds(100), 10_000)
        ]
        #expect(phases.allSatisfy { $0.configuration.warmupIterations == 3 })
        phases.forEach { configuration, metrics, duration, iterations in
            #expect(configuration.metrics.elementsEqual(metrics))
            #expect(configuration.maxDuration == duration)
            #expect(configuration.maxIterations == iterations)
        }
    }
}
