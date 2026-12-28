public import Benchmark
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum Measurement: String, CaseIterable, Sendable {
    case instructions, counted, timed

    static let current: Self = {
        let mode = ProcessInfo.processInfo.environment["BENCHMARK_MODE"] ?? Self.timed.rawValue
        switch Self(rawValue: mode) {
        case .timed?:
            hostConditions.forEach { condition in _ = Result { () throws(any Error) in try FileHandle.standardError.write(contentsOf: Data("refused: \(condition)\n".utf8)) } }
            return .timed
        case let measurement?: return measurement
        case nil: preconditionFailure("Unknown BENCHMARK_MODE \(mode.debugDescription). Expected one of: \(Self.allCases.map(\.rawValue).joined(separator: ", "))")
        }
    }()

    private static var hostConditions: [String] {
        let host = ProcessInfo.processInfo
        return (host.thermalState == .nominal ? [] : ["thermal state \(host.thermalState.rawValue) is above nominal"]) + (host.isLowPowerModeEnabled ? ["Low Power Mode is on"] : [])
    }

    func configuration(timedBy clocks: [BenchmarkMetric], moving costs: Set<Self>) -> Benchmark.Configuration {
        let (metrics, duration, iterations): ([BenchmarkMetric], Duration, Int) =
            switch self {
            case .instructions: ([.instructions], .milliseconds(100), 10_000)
            case .counted: ([.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta], .milliseconds(100), 10_000)
            case .timed: clocks.isEmpty ? ([.wallClock, .cpuTotal], .seconds(1), 10_000) : (clocks, .seconds(10), 240)
            }
        return Benchmark.Configuration(
            metrics: metrics, timeUnits: .nanoseconds, units: Dictionary(uniqueKeysWithValues: metrics.lazy.filter(\.countable).map { ($0, .count) }), warmupIterations: 3, maxDuration: duration,
            maxIterations: iterations, skip: !costs.contains(self))
    }
}
