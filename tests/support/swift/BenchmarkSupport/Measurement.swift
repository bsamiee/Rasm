public import Benchmark
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum Measurement: String, Sendable {
    case instructions, counted, timed, smoke

    public static var current: Self {
        let mode = ProcessInfo.processInfo.environment["BENCHMARK_MODE"] ?? Self.timed.rawValue
        return switch Self(rawValue: mode) {
        case let measurement?: measurement
        case nil: preconditionFailure("Unknown benchmark mode: \(mode)")
        }
    }

    public func configuration(tags: [String: String] = [:], timing additions: [BenchmarkMetric] = []) -> Benchmark.Configuration {
        let metrics: [BenchmarkMetric] =
            switch self {
            case .instructions: [.instructions]
            case .counted: [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta]
            case .timed: [.wallClock, .cpuTotal] + additions
            case .smoke: [.wallClock]
            }
        return .init(
            metrics: metrics, tags: tags, timeUnits: .nanoseconds, units: Dictionary(uniqueKeysWithValues: metrics.map { ($0, .count) }),
            warmupIterations: self == .smoke ? 0 : Benchmark.defaultConfiguration.warmupIterations, maxIterations: self == .smoke ? 1 : Benchmark.defaultConfiguration.maxIterations)
    }
}
