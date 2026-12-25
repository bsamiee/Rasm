internal import Configuration
internal import CustomDump
internal import Foundation
internal import InMemoryLogging
internal import InMemoryTracing
internal import Logging
internal import OTel
internal import ServiceLifecycle
internal import Synchronization
internal import TestSupport
internal import Testing
internal import Tracing

internal import struct os.OSSignposter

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

    @Test func configuresOTelSignalsAndPreferencesFallbacks() {
        let disabled = Telemetry.makeOTelConfiguration(from: ["OTEL_SDK_DISABLED": "true", "OTEL_LOGS_EXPORTER": "otlp"], serviceName: "example.test", serviceVersion: "1.0")
        expectNoDifference([disabled.logs.enabled, disabled.metrics.enabled, disabled.traces.enabled], [false, false, false])

        let enabled = Telemetry.makeOTelConfiguration(
            from: ["OTEL_METRICS_EXPORTER": "none", "OTEL_RESOURCE_ATTRIBUTES": "host.name=studio,team=imaging", "OTEL_METRIC_EXPORT_INTERVAL": "15000"], serviceName: "example.test",
            serviceVersion: "1.0", preferences: ["OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost:4319"])
        expectNoDifference([enabled.logs.enabled, enabled.metrics.enabled, enabled.traces.enabled], [true, false, true])
        expectNoDifference(enabled.serviceName, "example.test")
        expectNoDifference(enabled.logs.otlpExporter.endpoint, "http://localhost:4319/v1/logs")
        expectNoDifference(enabled.metrics.exportInterval, .milliseconds(15_000))
        expectNoDifference(enabled.resourceAttributes["service.version"], "1.0")
        expectNoDifference(enabled.resourceAttributes["host.name"], nil)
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

    @Test(.temporaryFolder, .timeLimit(.minutes(1))) func reloadSettingsUpdatesFilterRulesAndReportsUnrecognizedOnFileChange() async throws {
        let folder = try TemporaryFolder.current.url
        let file = folder.appending(component: "preferences.plist")
        try Data("initial\n".utf8).write(to: file)

        let provider = MutableInMemoryProvider(initialValues: [:])
        let (reloaded, reloadSignal) = AsyncStream<[(key: String, value: String, accepted: [String])]>.makeStream()
        let reported = Mutex<[(key: String, value: String, accepted: [String])]>([])
        let reloadCount = Mutex(0)
        let filter = LogFilter(roots: [Self.self])
        let scope = "\(String(reflecting: Self.self)).Sub"

        let sink = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in sink }
        let service = Telemetry.reloadSettings(
            watching: file, filter: filter, reporting: logger,
            didReload: {
                reloadCount.withLock { count in count += 1 }
                reloadSignal.yield(reported.withLock { failures in exchange(&failures, with: []) })
            }, { Telemetry.rules(from: ConfigReader(provider: provider)) { key, value, accepted in reported.withLock { failures in failures.append((key, value, accepted)) } } })
        let group = ServiceGroup(services: [service], logger: logger)
        let runner = Task { try await group.run() }
        defer { runner.cancel() }

        var events = reloaded.makeAsyncIterator()
        let initial = try #require(await events.next())
        #expect(initial.isEmpty)
        expectNoDifference(filter.level(for: scope), .info)
        provider.setValues([
            AbsoluteConfigKey(["log", "level"]): ConfigValue(.string("trace"), isSecret: false), AbsoluteConfigKey(["log", "filter"]): ConfigValue(.stringArray(["Bad=bogus"]), isSecret: false)
        ])
        try Data("updated\n".utf8).write(to: file)
        let changed = try #require(await events.next())
        await group.triggerGracefulShutdown()
        try await runner.value

        expectNoDifference(filter.level(for: scope), .trace)
        expectNoDifference(changed.map(\.key), ["log.filter"])
        expectNoDifference(changed.map(\.value), ["Bad=bogus"])
        expectNoDifference(changed.map(\.accepted), [["trace", "debug", "info", "notice", "warning", "error", "critical", "warn", "fatal"]])
        #expect(reloadCount.withLock { count in count } >= 2)
    }

    @Test func signpostTracerForwardsSpansAttributesAndErrorsToInnerTracer() {
        let inner = InMemoryTracer()
        let tracer = SignpostTracer(signposter: .disabled, tracer: inner)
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
