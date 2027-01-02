internal import Algorithms
internal import CasePaths
internal import Configuration
internal import Darwin
internal import Foundation
internal import Logging
internal import OTel
internal import System

// --- [VALUES] --------------------------------------------------------------------------

private let unsupportedPropagators: Set<Substring> = ["baggage", "b3", "b3multi", "jaeger", "xray", "otTrace"]
private let unsupportedSamplers: Set<String> = ["parentbased_jaeger_remote", "jaeger_remote", "xray"]

// --- [TYPES] ---------------------------------------------------------------------------

struct ExportSettings: Sendable {
    private let environment: [String: String]
    private let preferences: [String: String]
    let consoleLevel: Logging.Logger.Level?
    let exported: [ExportSignal]
    let refusals: [(signal: ExportSignal, key: String)]

    init(environment: [String: String], preferences: [AbsoluteConfigKey: ConfigValue] = [:]) {
        let preferred = preferences.compactMap { key, value -> (String, String)? in
            switch value.content {
            case .string(let text) where key.description.hasPrefix("OTEL_"): (key.description, text)
            case _: nil
            }
        }
        self.preferences = Dictionary(preferred) { _, last in last }
        let stated = self.preferences.merging(environment) { _, stated in stated }
        let environment = stated["OTEL_SDK_DISABLED"]?.lowercased() == "true" ? [:] : stated
        self.environment = environment
        func key(_ option: String, for signal: ExportSignal) -> String {
            let specific = "OTEL_EXPORTER_OTLP_\(signal.rawValue.uppercased())_\(option)"
            return environment[specific] == nil ? "OTEL_EXPORTER_OTLP_\(option)" : specific
        }
        let decisions = ExportSignal.allCases.map { signal -> ExportSignal.Destination in
            let exporter = environment["OTEL_\(signal.rawValue.uppercased())_EXPORTER"]
            return switch exporter {
            case "console" where signal == .logs: .console(environment["OTEL_SWIFT_LOG_LEVEL"].flatMap { Logging.Logger.Level(rawValue: $0.lowercased()) } ?? .info)
            case nil where environment[key("ENDPOINT", for: signal)] == nil: .disabled
            case "otlp", nil: Self.unsupportedKey(for: signal, transport: key("PROTOCOL", for: signal), in: environment).map { .unsupported(signal: signal, key: $0) } ?? .collector(signal)
            default: .disabled
            }
        }
        consoleLevel = decisions.compactMap { $0[case: \.console] }.first
        exported = decisions.compactMap { $0[case: \.collector] }
        refusals = decisions.compactMap { $0[case: \.unsupported] }
    }

    // --- [SIGNALS]

    private static func unsupportedKey(for signal: ExportSignal, transport: String, in environment: [String: String]) -> String? {
        let isZero: (String) -> Bool = { text in Int(text) == 0 }
        let limits: KeyValuePairs<String, (String) -> Bool> =
            switch signal {
            case .logs: ["OTEL_BLRP_SCHEDULE_DELAY": isZero, "OTEL_BLRP_MAX_EXPORT_BATCH_SIZE": isZero]
            case .metrics: ["OTEL_METRIC_EXPORT_INTERVAL": isZero]
            case .traces:
                [
                    "OTEL_TRACES_SAMPLER": { name in unsupportedSamplers.contains(name) }, "OTEL_PROPAGATORS": Self.installsUnsupportedPropagator, "OTEL_BSP_SCHEDULE_DELAY": isZero,
                    "OTEL_BSP_MAX_EXPORT_BATCH_SIZE": isZero
                ]
            }
        return environment[transport] == "grpc" ? transport : limits.first { key, refuses in environment[key].map(refuses) == true }?.key
    }

    private static func installsUnsupportedPropagator(_ text: String) -> Bool {
        let names = text.split(separator: ",")
        return names.allSatisfy { name in name == "tracecontext" || name == "none" || unsupportedPropagators.contains(name) }
            && names.prefix { name in name != "none" }.contains { name in unsupportedPropagators.contains(name) }
    }

    // --- [OTEL]

    func configuration(serviceName: String, resource: [String: () -> String?]) -> OTel.Configuration {
        let pairs: [[Substring.UTF8View]] = (environment["OTEL_RESOURCE_ATTRIBUTES"] ?? "").utf8.split(separator: UInt8(ascii: ",")).map { pair in
            pair.split(separator: UInt8(ascii: "="), maxSplits: 1)
        }
        let isValid = pairs.allSatisfy { pair in pair.count == 2 }
        let named: Set<String> = isValid ? Set(pairs.map { pair in String(String(decoding: pair[0], as: UTF8.self).trimming(while: \.isWhitespace)) }) : []
        let milliseconds = environment["OTEL_METRIC_EXPORT_INTERVAL"].flatMap { text in Int(text) } ?? 0
        var configuration = OTel.Configuration.default
        configuration.serviceName = serviceName
        configuration.resourceAttributes = exported.isEmpty ? [:] : resource.compactMapKeyedValues { name, read in named.contains(name) ? nil : read() }
        configuration.metrics.exportInterval = milliseconds > 0 ? .milliseconds(milliseconds) : configuration.metrics.exportInterval
        return configuration
    }

    func lending<Value>(reporting logger: Logging.Logger? = nil, _ body: () -> Value) -> Value {
        func apply(_ entries: [String: String], _ change: (String, String) -> Int32) -> [String: String] {
            Dictionary(
                uniqueKeysWithValues: entries.compactMap { key, value in
                    switch change(key, value) {
                    case 0: return (key, value)
                    default:
                        logger?.warning("OpenTelemetry environment change failed", error: Errno(rawValue: errno), metadata: ["environment_key": "\(key, privacy: .public)"])
                        return nil
                    }
                })
        }
        let requested = exported.isEmpty ? [:] : preferences
        let missing = requested.filter { key, _ in unsafe getenv(key) == nil }
        let lent = apply(missing) { key, value in unsafe setenv(key, value, 0) }
        defer { _ = apply(lent) { key, _ in unsafe unsetenv(key) } }
        return body()
    }
}

enum ExportSignal: String, CaseIterable {
    @CasePathable fileprivate enum Destination {
        case disabled
        case collector(ExportSignal)
        case console(Logging.Logger.Level)
        case unsupported(signal: ExportSignal, key: String)
    }

    case logs
    case metrics
    case traces
}
