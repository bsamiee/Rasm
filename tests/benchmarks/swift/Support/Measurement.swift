internal import Benchmark
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

package enum Measurement: String, CaseIterable, Sendable {
    case instructions, counted, timed

    static let current: Self = {
        let host = ProcessInfo.processInfo
        let mode = host.environment["BENCHMARK_MODE"] ?? Self.timed.rawValue
        switch Self(rawValue: mode) {
        case .timed?:
            let thermal = host.thermalState
            let conditions = (thermal == .nominal ? [] : ["thermal state \(thermal.rawValue) is above nominal"]) + (host.isLowPowerModeEnabled ? ["Low Power Mode is on"] : [])
            conditions.forEach { condition in _ = Result { () throws(any Error) in try FileHandle.standardError.write(contentsOf: Data("refused: \(condition)\n".utf8)) } }
            return .timed
        case let measurement?: return measurement
        case nil: preconditionFailure("Unknown BENCHMARK_MODE \(mode.debugDescription). Expected one of: \(Self.allCases.map(\.rawValue).joined(separator: ", "))")
        }
    }()

    func configuration(timedBy clocks: [BenchmarkMetric], moving costs: Set<Self>) -> Benchmark.Configuration {
        let metrics: [BenchmarkMetric] =
            switch self {
            case .instructions: [.instructions]
            case .counted: [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta]
            case .timed: clocks.isEmpty ? [.wallClock, .cpuTotal] : clocks
            }
        let custom = self == .timed && !clocks.isEmpty
        let duration: Duration = self == .timed ? .seconds(custom ? 10 : 1) : .milliseconds(100)
        return Benchmark.Configuration(
            metrics: metrics, timeUnits: .nanoseconds, units: Dictionary(uniqueKeysWithValues: metrics.lazy.filter(\.countable).map { ($0, .count) }), warmupIterations: 3, maxDuration: duration,
            maxIterations: custom ? 240 : 10_000, skip: !costs.contains(self))
    }
}
