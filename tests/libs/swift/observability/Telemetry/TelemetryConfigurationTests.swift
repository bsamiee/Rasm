internal import Configuration
internal import CustomDump
internal import Foundation
internal import InMemoryLogging
internal import InMemoryTracing
internal import Logging
internal import OTel
internal import ServiceLifecycle
internal import Synchronization
internal import Testing
internal import Tracing
internal import struct os.OSSignposter

@testable internal import Telemetry

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct TelemetryConfigurationTests {
    @Test
    func configuresOTelSignalsAndPreferencesFallbacks() {
        let disabled = Telemetry.makeOTelConfiguration(
            from: ["OTEL_SDK_DISABLED": "true", "OTEL_LOGS_EXPORTER": "otlp"],
            serviceName: "example.test",
            serviceVersion: "1.0",
        )
        expectNoDifference([disabled.logs.enabled, disabled.metrics.enabled, disabled.traces.enabled], [false, false, false])

        let enabled = Telemetry.makeOTelConfiguration(
            from: ["OTEL_LOGS_EXPORTER": "otlp", "OTEL_METRICS_EXPORTER": "none"],
            serviceName: "example.test",
            serviceVersion: "1.0",
            preferences: [
                "OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost:4319",
                "OTEL_METRIC_EXPORT_INTERVAL": "15000",
            ],
        )
        expectNoDifference([enabled.logs.enabled, enabled.metrics.enabled, enabled.traces.enabled], [true, false, false])
        expectNoDifference(enabled.serviceName, "example.test")
        expectNoDifference(enabled.logs.otlpExporter.endpoint, "http://localhost:4319")
        expectNoDifference(enabled.metrics.exportInterval, .milliseconds(15_000))
        expectNoDifference(enabled.resourceAttributes["service.version"], "1.0")
    }

    @Test
    func parsesLogFilterRulesAndReportsUnrecognizedLevels() {
        let reported = Mutex<[(variable: String, value: String, accepted: [String])]>([])
        let provider = InMemoryProvider(values: [
            AbsoluteConfigKey(["log", "level"]): ConfigValue(.string("debug"), isSecret: false),
            AbsoluteConfigKey(["log", "filter"]): ConfigValue(.stringArray(["Net=trace", "Bad=bogus"]), isSecret: false),
        ])
        let configuration = Telemetry.Configuration(
            serviceName: "example.test",
            logsDirectory: URL.temporaryDirectory,
            settings: ConfigReader(provider: provider),
            diagnostics: .init(reportUnrecognized: { variable, value, accepted in
                reported.withLock { held in held.append((variable, value, accepted)) }
            }),
        )
        let filter = LogFilter(roots: [Self.self], rules: Telemetry.rules(for: configuration))
        expectNoDifference(filter.level(for: "TelemetryTests.Sub"), .debug)
        expectNoDifference(filter.level(for: "Net.Socket"), .trace)
        let failures = reported.withLock { held in held }
        expectNoDifference(failures.map(\.variable), ["log.filter"])
        expectNoDifference(failures.map(\.value), ["Bad=bogus"])
    }

    @Test
    func reloadSettingsUpdatesFilterRulesAndReportsUnrecognizedOnFileChange() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
        }
        let file = folder.appending(component: "preferences.plist")
        try Data("initial\n".utf8).write(to: file)

        let provider = MutableInMemoryProvider(initialValues: [:])
        let (synced, syncSignal) = AsyncStream<Void>.makeStream()
        let syncCount = Mutex(0)
        let unrecognizedCount = Mutex(0)
        let configuration = Telemetry.Configuration(
            serviceName: "example.test",
            logsDirectory: folder,
            settings: ConfigReader(provider: provider),
            diagnostics: .init(logUnrecognized: { _ in
                unrecognizedCount.withLock { count in count += 1 }
                syncSignal.yield()
            }),
            preferences: .init(
                file: file,
                sync: { previous in
                    let next = syncCount.withLock { count in
                        count += 1
                        return count
                    }
                    if next >= 2 {
                        provider.setValue(ConfigValue(.string("trace"), isSecret: false), forKey: AbsoluteConfigKey(["log", "level"]))
                    }
                    return previous
                },
            ),
        )
        let filter = LogFilter(roots: [Self.self])
        expectNoDifference(filter.level(for: "TelemetryTests.Sub"), .info)

        let sink = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in sink }
        let reloadService = Telemetry.reloadSettings(configuration: configuration, filter: filter, reporting: logger)
        let service = try #require(reloadService)
        let group = ServiceGroup(services: [service], logger: logger)
        let runner = Task { try await group.run() }

        var events = synced.makeAsyncIterator()
        _ = await events.next()
        try Data("updated\n".utf8).write(to: file)
        _ = await events.next()
        await group.triggerGracefulShutdown()
        try await runner.value

        expectNoDifference(filter.level(for: "TelemetryTests.Sub"), .trace)
        let unrecognizedCalls = unrecognizedCount.withLock { count in count }
        #expect(unrecognizedCalls >= 2)
    }

    @Test
    func signpostTracerForwardsSpansAttributesAndErrorsToInnerTracer() {
        let inner = InMemoryTracer()
        let tracer = SignpostTracer(signposter: OSSignposter(subsystem: "example.test", category: .pointsOfInterest), tracer: inner)
        let context = InstrumentationContext.topLevel
        tracer.withSpan("capture", context: context, ofKind: .internal) { span in
            span.attributes["frame"] = 1
            span.addEvent("encoded")
            span.recordError(CancellationError())
            span.setStatus(SpanStatus(code: .error, message: "stopped"))
        }
        expectNoDifference(inner.finishedSpans.map(\.operationName), ["capture"])
        expectNoDifference(inner.finishedSpans.first?.attributes["frame"]?.toSpanAttribute(), .int64(1))
        expectNoDifference(inner.finishedSpans.first?.events.map(\.name), ["encoded"])
        expectNoDifference(inner.finishedSpans.first?.status, SpanStatus(code: .error, message: "stopped"))
    }
}
