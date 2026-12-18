public import Benchmark
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public enum Measurement: String, CaseIterable, Sendable {
    case instructions, counted, timed, smoke

    public static let current: Self = {
        let mode = ProcessInfo.processInfo.environment["BENCHMARK_MODE"] ?? Self.timed.rawValue
        return switch Self(rawValue: mode) {
        case let measurement?: measurement
        case nil: preconditionFailure("Unknown BENCHMARK_MODE \(mode.debugDescription). Expected one of: \(Self.allCases.map(\.rawValue).joined(separator: ", "))")
        }
    }()

    public func configuration(
        tags: [String: String] = [:], timing additions: [BenchmarkMetric] = [], from defaults: Benchmark.Configuration = Benchmark.defaultConfiguration
    ) -> Benchmark.Configuration {
        let metrics: [BenchmarkMetric] =
            switch self {
            case .instructions: [.instructions]
            case .counted: [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta]
            case .timed: [.wallClock, .cpuTotal] + additions
            case .smoke: [.wallClock]
            }
        let positions = Dictionary(metrics.enumerated().lazy.map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let selected = metrics.enumerated().compactMap { positions[$0.element] == $0.offset ? $0.element : nil }
        let limits =
            switch self {
            case .smoke: (warmup: 0, iterations: 1, duration: max(defaults.maxDuration, .nanoseconds(1)))
            case .instructions, .counted, .timed: (warmup: defaults.warmupIterations, iterations: defaults.maxIterations, duration: defaults.maxDuration)
            }
        var configuration = defaults
        configuration.metrics = selected
        configuration.tags = defaults.tags.merging(tags) { _, value in value }
        configuration.timeUnits = .nanoseconds
        configuration.units = Dictionary(uniqueKeysWithValues: selected.lazy.filter(\.countable).map { ($0, .count) })
        (configuration.warmupIterations, configuration.maxIterations, configuration.maxDuration) = (limits.warmup, limits.iterations, limits.duration)
        return configuration
    }
}
