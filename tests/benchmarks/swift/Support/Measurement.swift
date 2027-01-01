internal import Benchmark
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

package enum Measurement: String, CaseIterable, Codable, Sendable {
    case instructions, counted, timed

    package static let current: Self? = {
        let host = ProcessInfo.processInfo
        return select(mode: host.environment["BENCHMARK_MODE"], thermal: host.thermalState, lowPower: host.isLowPowerModeEnabled) { line in
            _ = Result { () throws(any Error) in try FileHandle.standardError.write(contentsOf: Data("\(line)\n".utf8)) }
        }
    }()

    static func select(mode: String?, thermal: @autoclosure () -> ProcessInfo.ThermalState, lowPower: @autoclosure () -> Bool, emit: (String) -> Void) -> Self? {
        let requested = mode ?? timed.rawValue
        switch Self(rawValue: requested) {
        case .timed?:
            let state = thermal()
            let reasons = [state == .nominal ? nil : "thermal state \(state.rawValue) is above nominal", lowPower() ? "Low Power Mode is on" : nil].compactMap(\.self)
            reasons.forEach { emit("refused: \($0)") }
            return reasons.isEmpty ? .timed : nil
        case let measurement?: return measurement
        case nil: preconditionFailure("Unknown BENCHMARK_MODE \(requested.debugDescription). Expected one of: \(allCases.map(\.rawValue).joined(separator: ", "))")
        }
    }

    func configuration(timedBy clocks: [BenchmarkMetric], moving costs: Set<Self>) -> Benchmark.Configuration {
        let (metrics, duration, iterations): ([BenchmarkMetric], Duration, Int) =
            switch self {
            case .instructions: ([.instructions], .milliseconds(100), 10_000)
            case .counted: ([.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta], .milliseconds(100), 10_000)
            case .timed where clocks.isEmpty: ([.wallClock, .cpuTotal], .seconds(1), 10_000)
            case .timed: (clocks, .seconds(10), 240)
            }
        return Benchmark.Configuration(
            metrics: metrics, timeUnits: .nanoseconds, units: Dictionary(uniqueKeysWithValues: metrics.lazy.filter(\.countable).map { ($0, .count) }), warmupIterations: 3, maxDuration: duration,
            maxIterations: iterations, skip: !costs.contains(self))
    }
}
