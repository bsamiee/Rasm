internal import Benchmark
internal import Foundation
internal import Testing

@testable internal import BenchmarkSupport

// --- [TESTS] ---------------------------------------------------------------------------

struct MeasurementTests {
    @Test(arguments: [nil, "timed"]) func acceptsNominalPower(mode: String?) {
        var lines: [String] = []
        let selection = BenchmarkSupport.Measurement.select(mode: mode, thermal: .nominal, lowPower: false) { lines.append($0) }
        #expect(selection == BenchmarkSupport.Measurement.timed)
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
        let (timeUnits, warmupIterations) = (BenchmarkTimeUnits.nanoseconds, 3)
        let phases: [(mode: BenchmarkSupport.Measurement, clocks: [BenchmarkMetric], metrics: [BenchmarkMetric], duration: Duration, iterations: Int)] = [
            (.timed, [clock], [clock], .seconds(10), 240), (.timed, [], [.wallClock, .cpuTotal], .seconds(1), 10_000),
            (.counted, [clock], [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta], .milliseconds(100), 10_000),
            (.instructions, [clock], [.instructions], .milliseconds(100), 10_000)
        ]
        phases.forEach { mode, clocks, metrics, duration, iterations in
            let configuration = mode.configuration(timedBy: clocks, moving: [mode])
            let counted: Set<BenchmarkMetric> = mode == .timed && clocks.isEmpty ? [] : Set(metrics)
            #expect(configuration.timeUnits == timeUnits)
            #expect(Set(configuration.units.keys) == counted)
            #expect(configuration.units.values.allSatisfy { $0 == .count })
            #expect(configuration.warmupIterations == warmupIterations)
            #expect(configuration.metrics.elementsEqual(metrics))
            #expect(configuration.maxDuration == duration)
            #expect(configuration.maxIterations == iterations)
        }
    }
}
