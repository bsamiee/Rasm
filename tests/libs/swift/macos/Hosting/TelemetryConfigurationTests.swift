internal import Configuration
internal import CustomDump
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import OTel
internal import ServiceLifecycle
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private final class UnresolvedHost: ProcessInfo, @unchecked Sendable {
    override var hostName: String {
        Issue.record("The launch waits for the network to name this host")
        return "resolved.example"
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TelemetryConfigurationTests {
    @Test func namesTheHostOfAnExportWithoutAskingTheNetwork() {
        let configuration = Telemetry.makeOTelConfiguration(from: ["OTEL_LOGS_EXPORTER": "otlp"], serviceName: "example.test", serviceVersion: nil, process: UnresolvedHost())
        #expect(configuration.resourceAttributes["host.name"]?.isEmpty == false)
    }

    @Test(arguments: [
        (["OTEL_LOGS_EXPORTER": "otlp"], [true, false, false]), (["OTEL_LOGS_EXPORTER": "console"], [true, false, false]), (["OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost"], [true, true, true]),
        (["OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost", "OTEL_METRICS_EXPORTER": "none"], [true, false, true]), (["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "http://localhost"], [false, false, true]),
        (["OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost", "OTEL_SDK_DISABLED": "TRUE"], [false, false, false]), ([:], [false, false, false])
    ]) func exportsTheSignalsAPersonAskedFor(stated: [String: String], signals: [Bool]) {
        let configuration = Telemetry.makeOTelConfiguration(from: stated, serviceName: "example.test", serviceVersion: "1.0")
        expectNoDifference([configuration.logs.enabled, configuration.metrics.enabled, configuration.traces.enabled], signals)
    }

    @Test func keepsTheResourceAPersonStated() {
        let stated = ["OTEL_LOGS_EXPORTER": "otlp", "OTEL_RESOURCE_ATTRIBUTES": "host.name=studio, service.version=2", "OTEL_METRIC_EXPORT_INTERVAL": "15000"]
        let configuration = Telemetry.makeOTelConfiguration(from: stated, serviceName: "example.test", serviceVersion: "1.0")
        expectNoDifference([configuration.resourceAttributes["host.name"], configuration.resourceAttributes["service.version"]], [nil, nil])
        expectNoDifference(configuration.resourceAttributes["os.type"], "darwin")
        expectNoDifference(configuration.metrics.exportInterval, .seconds(15))
    }

    @Test func lendsEveryPreferenceToTheExportersUnderTheEnvironmentAndTakesItBack() {
        let (preferred, both) = ("OTEL_EXPORTER_OTLP_HEADERS_\(UInt32.random(in: 0 ... .max))", "OTEL_EXPORTER_OTLP_TIMEOUT_\(UInt32.random(in: 0 ... .max))")
        _ = unsafe setenv(both, "environment", 1)
        defer { _ = unsafe unsetenv(both) }
        let values: () -> [String?] = { [preferred, both].map { key in ProcessInfo.processInfo.environment[key] } }
        let read = Telemetry.lending([preferred: "defaults", both: "defaults"], values)
        expectNoDifference([read, values()], [["defaults", "environment"], [nil, "environment"]])
    }

    @Test func parsesLogFilterRulesAndReportsUnrecognizedLevels() {
        let reported = Mutex<[(variable: String, value: String, accepted: [String])]>([])
        let provider = InMemoryProvider(values: [
            AbsoluteConfigKey(["log", "level"]): ConfigValue(.string("debug"), isSecret: false),
            AbsoluteConfigKey(["log", "filter"]): ConfigValue(.stringArray(["Net=trace", "Bad=bogus"]), isSecret: false)
        ])
        let rules = Telemetry.rules(from: ConfigReader(provider: provider)) { variable, value, accepted in reported.withLock { held in held.append((variable, value, accepted)) } }
        let filter = LogFilter(roots: [Self.self], rules: rules)
        expectNoDifference(filter.level(for: "\(String(reflecting: Self.self)).Sub"), .debug)
        expectNoDifference(filter.level(for: "Net.Socket"), .trace)
        let failures = reported.withLock { held in held }
        expectNoDifference(failures.map(\.variable), ["log.filter"])
        expectNoDifference(failures.map(\.value), ["Bad=bogus"])
    }

    @Test func everyLevelAReportNamesIsTaken() throws {
        var refused: [String: [String]] = [:]
        let read = { (level: String) in
            let provider = InMemoryProvider(values: [AbsoluteConfigKey(["log", "level"]): ConfigValue(.string(level), isSecret: false)])
            _ = Telemetry.rules(from: ConfigReader(provider: provider)) { _, value, accepted in refused[value] = accepted }
        }
        read("bogus")
        let accepted = try #require(refused["bogus"])
        accepted.forEach(read)
        expectNoDifference(refused, ["bogus": accepted])
    }

    @Test(.temporaryFolder, .timeLimit(.minutes(1))) func aSavedPreferenceFileSetsTheLevelInUse() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "level")
        try Data("error".utf8).write(to: file)
        let (filter, logger) = (LogFilter(roots: []), Logger(label: "reload") { _ in InMemoryLogHandler() })
        let (levels, level) = AsyncStream<Logger.Level>.makeStream()
        let service = Telemetry.reloadSettings(
            watching: file, filter: filter, reporting: logger, didReload: { level.yield(filter.level(for: "Net")) },
            {
                LogFilter.Rules(
                    others: FileManager.default.contents(atPath: file.path(percentEncoded: false)).flatMap { text in Logger.Level(rawValue: String(decoding: text, as: UTF8.self)) } ?? .critical)
            })
        let group = ServiceGroup(services: [service], logger: logger)
        async let running: Void = group.run()
        #expect(await levels.contains { level in level == .error })
        try Data("trace".utf8).write(to: file)
        #expect(await levels.contains { level in level == .trace })
        await group.triggerGracefulShutdown()
        try await running
    }
}
