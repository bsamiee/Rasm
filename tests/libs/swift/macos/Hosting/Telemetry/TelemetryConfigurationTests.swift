internal import Configuration
internal import CustomDump
internal import Darwin
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import OTel
internal import ServiceLifecycle
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private let endpoint = ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost"]

private let requests: [(environment: [String: String], signals: [ExportSignal], console: Logger.Level?)] = [
    ([:], [], nil), (endpoint, [.logs, .metrics, .traces], nil), (["OTEL_LOGS_EXPORTER": "otlp"], [.logs], nil), (["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "http://localhost"], [.traces], nil),
    (["OTEL_LOGS_EXPORTER": "console"], [], .info), (["OTEL_LOGS_EXPORTER": "console", "OTEL_SWIFT_LOG_LEVEL": "debug"], [], .debug),
    (endpoint.merging(["OTEL_METRICS_EXPORTER": "none"]) { _, last in last }, [.logs, .traces], nil), (endpoint.merging(["OTEL_SDK_DISABLED": "TRUE"]) { _, last in last }, [], nil),
    (["OTEL_TRACES_EXPORTER": "otlp", "OTEL_PROPAGATORS": "none,baggage"], [.traces], nil), (["OTEL_TRACES_EXPORTER": "otlp", "OTEL_PROPAGATORS": "baggage,unknown"], [.traces], nil)
]

private let refusals: [(signal: ExportSignal, key: String, value: String)] = [
    (.logs, "OTEL_EXPORTER_OTLP_LOGS_PROTOCOL", "grpc"), (.logs, "OTEL_BLRP_SCHEDULE_DELAY", "0"), (.logs, "OTEL_BLRP_MAX_EXPORT_BATCH_SIZE", "0"), (.metrics, "OTEL_METRIC_EXPORT_INTERVAL", "0"),
    (.traces, "OTEL_BSP_SCHEDULE_DELAY", "0"), (.traces, "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "0"), (.traces, "OTEL_TRACES_SAMPLER", "xray"), (.traces, "OTEL_PROPAGATORS", "b3"),
    (.traces, "OTEL_PROPAGATORS", "baggage,none")
]

private let resources: [(stated: String, expected: [String])] = [
    ("host.name=studio, service.version=2", ["os.type"]), ("os.type=custom", ["host.name", "service.version"]), ("bad-entry", ["host.name", "os.type", "service.version"])
]

private func setting(_ key: String..., to content: ConfigContent) -> [AbsoluteConfigKey: ConfigValue] { [AbsoluteConfigKey(key): ConfigValue(content, isSecret: false)] }

// --- [TESTS] ---------------------------------------------------------------------------

struct TelemetryConfigurationTests {

    // --- [EXPORT]

    @Test(arguments: requests) func exportsTheSignalsItsEnvironmentAsksFor(environment: [String: String], signals: [ExportSignal], console: Logger.Level?) {
        let settings = ExportSettings(environment: environment)
        expectNoDifference(settings.exported, signals)
        expectNoDifference(settings.consoleLevel, console)
        var reads = 0
        _ = settings.configuration(
            serviceName: "example.test",
            resource: [
                "host.id": {
                    reads += 1
                    return nil
                }
            ])
        expectNoDifference(reads, signals.isEmpty ? 0 : 1)
    }

    @Test(arguments: refusals) func aSettingItsExporterCannotTakeStopsThatSignalAlone(signal: ExportSignal, key: String, value: String) {
        let settings = ExportSettings(environment: endpoint.merging([key: value]) { _, last in last })
        expectNoDifference(settings.exported, ExportSignal.allCases.filter { other in other != signal })
        expectNoDifference(settings.refusals.map(\.key), [key])
    }

    @Test func aPreferenceForOneSignalKeepsTheSharedSettingsOfTheEnvironment() {
        let settings = ExportSettings(environment: ["OTEL_EXPORTER_OTLP_PROTOCOL": "grpc"], preferences: setting("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", to: .string("http://localhost/v1/traces")))
        expectNoDifference(settings.exported, [])
        expectNoDifference(settings.refusals.map(\.signal), [.traces])
    }

    @Test(arguments: resources) func readsOnlyTheAttributesNobodyStated(stated: String, expected: [String]) {
        let settings = ExportSettings(environment: ["OTEL_LOGS_EXPORTER": "otlp", "OTEL_RESOURCE_ATTRIBUTES": stated, "OTEL_METRIC_EXPORT_INTERVAL": "15000"])
        let names = ["host.name", "service.version", "os.type"]
        var reads: [String] = []
        func reading(_ name: String) -> () -> String? {
            {
                reads.append(name)
                return "local"
            }
        }
        let configuration = settings.configuration(serviceName: "example.test", resource: Dictionary(uniqueKeysWithValues: names.map { name in (name, reading(name)) }))
        expectNoDifference(reads.sorted(), expected)
        expectNoDifference(names.filter { name in configuration.resourceAttributes[name] == "local" }.sorted(), expected)
        expectNoDifference(configuration.serviceName, "example.test")
        expectNoDifference(configuration.metrics.exportInterval, .seconds(15))
    }

    @Test(arguments: [(ExportSignal.allCases, ["logs", nil, "traces"]), ([.metrics, .traces], [nil, nil, "traces"])]) func aBackendThatCannotStartLeavesItsSiblingsRunning(
        exported: [ExportSignal], expected: [String?]
    ) {
        let store = InMemoryLogHandler()
        let started = Telemetry.makeOTelBackends(
            configuration: .default, exporting: exported, diagnostics: Logger(label: "otel") { _ in store }, logs: { _ in "logs" },
            metrics: { _ throws(any Error) -> String in throw Refusal("metrics") }, traces: { _ in "traces" })
        expectNoDifference([started.logs, started.metrics, started.traces], expected)
        expectNoDifference(store.entries.map { entry in entry.error as? Refusal }, [Refusal("metrics")])
    }

    @Test func lendsItsPreferencesToTheExportersUnderTheEnvironmentAndTakesThemBack() async {
        await #expect(processExitsWith: .success) {
            let keys = ["OTEL_ABSENT", "OTEL_STATED", "OTEL_EMPTY"]
            unsafe unsetenv("OTEL_ABSENT")
            unsafe setenv("OTEL_STATED", "environment", 1)
            unsafe setenv("OTEL_EMPTY", "", 1)
            let preferences = Dictionary(uniqueKeysWithValues: keys.map { key in (AbsoluteConfigKey([key]), ConfigValue(.string("preference"), isSecret: false)) })
            let settings = ExportSettings(environment: endpoint.merging(["OTEL_STATED": "environment", "OTEL_EMPTY": ""]) { _, last in last }, preferences: preferences)
            func read() -> [String?] { keys.map { key in ProcessInfo.processInfo.environment[key] } }
            let lent = settings.lending(read)
            expectNoDifference(lent, ["preference", "environment", ""])
            expectNoDifference(read(), [nil, "environment", ""])
            let refused = settings.lending { () -> Result<Void, Refusal> in
                expectNoDifference(read(), ["preference", "environment", ""])
                return .failure(Refusal("factory"))
            }
            #expect(throws: Refusal("factory")) { try refused.get() }
            expectNoDifference(read(), [nil, "environment", ""])
        }
    }

    // --- [LEVELS]

    @Test func aRuleWithNoKnownLevelIsReportedAndTheOthersHold() {
        let provider = InMemoryProvider(values: setting("log", "level", to: .string("debug")).merging(setting("log", "filter", to: .stringArray(["Net=trace", "Bad=bogus"]))) { _, last in last })
        var reported: [String: [String]] = [:]
        let rules = Telemetry.rules(from: ConfigReader(provider: provider)) { variable, values, _ in reported[variable.description] = values }
        expectNoDifference(rules, LogFilter.Rules(level: .debug, scopes: ["Net": .trace]))
        expectNoDifference(reported, ["log.level": [], "log.filter": ["Bad=bogus"]])
    }

    @Test func everyLevelAReportNamesIsTaken() throws {
        var refused: [String: [String]] = [:]
        func read(_ level: String) {
            _ = Telemetry.rules(from: ConfigReader(provider: InMemoryProvider(values: setting("log", "level", to: .string(level))))) { _, values, accepted in
                values.forEach { value in refused[value] = accepted }
            }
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
                let text = FileManager.default.contents(atPath: file.path(percentEncoded: false)).map { data in String(decoding: data, as: UTF8.self) }
                return LogFilter.Rules(others: text.flatMap(Logger.Level.init(rawValue:)) ?? .critical)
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
