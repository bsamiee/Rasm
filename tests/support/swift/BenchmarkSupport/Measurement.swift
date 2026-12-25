public import Benchmark
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum Measurement: String, CaseIterable, Sendable {
    case instructions, counted, timed

    public static let current: Self = {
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

    public func configuration(
        tags: [String: String] = [:], timing additions: [BenchmarkMetric] = [], from defaults: Benchmark.Configuration = Benchmark.defaultConfiguration
    ) -> Benchmark.Configuration {
        let metrics: [BenchmarkMetric] =
            switch self {
            case .instructions: [.instructions]
            case .counted: [.mallocCountTotal, .mallocBytesCount, .memoryLeakedBytes, .retainCount, .releaseCount, .retainReleaseDelta]
            case .timed: [.wallClock, .cpuTotal] + additions
            }
        let positions = Dictionary(metrics.enumerated().lazy.map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let selected = metrics.enumerated().compactMap { positions[$0.element] == $0.offset ? $0.element : nil }
        var configuration = defaults
        configuration.metrics = selected
        configuration.tags = defaults.tags.merging(tags) { _, value in value }
        configuration.timeUnits = .nanoseconds
        configuration.units = Dictionary(uniqueKeysWithValues: selected.lazy.filter(\.countable).map { ($0, .count) })
        return configuration
    }
}
