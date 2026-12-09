package import Applications
import AsyncAlgorithms
import CasePathsCore
import Configuration
import CoreMetrics
import Diagnostics
import Encoding
import Files
import Foundation
import Host
import Instrumentation
import Logging
import OTel
import OTelSemanticConventions
import Processes
package import ServiceLifecycle
import System
import Tracing

import class os.OSSignpostIntervalState
import struct os.OSSignposter

// --- [TYPES] ---------------------------------------------------------------------------

private enum LogTarget: String, CaseIterable {
    case file
    case stderr
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let unsupported: [String: Set<Substring>] = [
    "OTEL_PROPAGATORS": ["baggage", "b3", "b3multi", "jaeger", "xray", "otTrace"],
    "OTEL_TRACES_SAMPLER": ["parentbased_jaeger_remote", "jaeger_remote", "xray"],
]

// --- [MODELS] --------------------------------------------------------------------------

private struct Positive: ExpressibleByConfigInt {
    let configInt: Int

    init?(configInt: Int) {
        guard configInt > 0 else { return nil }
        self.configInt = configInt
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct SignpostTracer: Tracer {
    // --- [SPANS]

    struct Span: Tracing.Span {
        static let name: StaticString = "span"

        let span: any Tracing.Span
        let signposter: OSSignposter
        let interval: OSSignpostIntervalState

        var context: InstrumentationContext { span.context }
        var isRecording: Bool { span.isRecording }
        var operationName: String {
            get { span.operationName }
            nonmutating set { span.operationName = newValue }
        }
        var attributes: SpanAttributes {
            get { span.attributes }
            nonmutating set { span.attributes = newValue }
        }

        func setStatus(_ status: SpanStatus) { span.setStatus(status) }
        func addEvent(_ event: SpanEvent) { span.addEvent(event) }
        func addLink(_ link: SpanLink) { span.addLink(link) }

        func recordError<Instant: TracerInstant>(_ error: any Error, attributes: SpanAttributes, at instant: @autoclosure () -> Instant) {
            span.recordError(error, attributes: attributes, at: instant())
        }

        func end<Instant: TracerInstant>(at instant: @autoclosure () -> Instant) {
            signposter.endInterval(Self.name, interval)
            span.end(at: instant())
        }
    }

    let signposter: OSSignposter
    let tracer: any Tracer

    func startSpan<Instant: TracerInstant>(
        _ operationName: String,
        context: @autoclosure () -> InstrumentationContext,
        ofKind kind: SpanKind,
        at instant: @autoclosure () -> Instant,
        function: String,
        file fileID: String,
        line: UInt,
    ) -> Span {
        let interval = signposter.beginInterval(Span.name, id: signposter.makeSignpostID(), "\(operationName, privacy: .public)")
        let span = tracer.startSpan(operationName, context: context(), ofKind: kind, at: instant(), function: function, file: fileID, line: line)
        return Span(span: span, signposter: signposter, interval: interval)
    }

    @available(*, deprecated)
    func forceFlush() { tracer.forceFlush() }

    // --- [PROPAGATION]

    func extract<Carrier, Extract: Extractor>(_ carrier: Carrier, into context: inout InstrumentationContext, using extractor: Extract) where Extract.Carrier == Carrier {
        tracer.extract(carrier, into: &context, using: extractor)
    }

    func inject<Carrier, Inject: Injector>(_ context: InstrumentationContext, into carrier: inout Carrier, using injector: Inject) where Inject.Carrier == Carrier {
        tracer.inject(context, into: &carrier, using: injector)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

package enum Telemetry {
    // --- [BOOTSTRAP]

    package static func bootstrap(scopes: [Any.Type], identity: AppIdentity = .current, logRetention: Duration? = nil) -> ServiceGroup {
        let (process, environment) = (ProcessInfo.processInfo, ProcessInfo.processInfo.environment)
        let stated: [String: String] = identity.preferences.reduce(into: environment) { stated, entry in
            guard case .string(let value) = entry.value.content, entry.key.description.hasPrefix("OTEL_") else { return }
            stated[entry.key.description] = stated[entry.key.description] ?? value
        }
        var configuration = makeOTelConfiguration(from: stated, identity: identity, process: process)
        let filter = LogFilter(roots: scopes, rules: rules(for: identity))
        let resource: Logging.Logger.Metadata = [
            OTelAttribute.service.name: .string(identity.identifier),
            OTelAttribute.service.version: identity.version.map(Logging.Logger.MetadataValue.string),
            OTelAttribute.process.pid: .stringConvertible(process.processIdentifier),
        ]
        .compactMapValues(\.self)
        let positive: (ConfigKey) -> Int? = { key in identity.settings.int(forKey: identity.unrecognized.key(key, accepting: ["greater than 0"]), as: Positive.self)?.configInt }
        let size: UInt = positive("log.size").map(UInt.init) ?? 8 << 20
        let retention: Duration = positive("log.age").map { seconds in .seconds(seconds) } ?? logRetention ?? .seconds(86_400)
        let backups: UInt = positive("log.backups").map(UInt.init) ?? 7
        let file = RotatingFile(identity.logs.appending(path: "\(process.processName).log", directoryHint: .notDirectory), size: size, age: retention, backups: backups)
        let target = identity.settings.string(forKey: identity.unrecognized.key("log.target", accepting: LogTarget.allCases.map(\.rawValue)), as: LogTarget.self, default: .file)
        let interactive = target == .file && isatty(STDERR_FILENO) == 1
        let keys = OTel.Configuration.LoggingMetadataProviderConfiguration.default
        let span = OTel.makeLoggingMetadataProvider(configuration: keys)
        let provider = Logging.Logger.MetadataProvider {
            let context = span.get()
            guard !context.isEmpty else { return [:] }
            return context.merging([keys.traceFlagsKey: InstrumentationContext.current?.otelIsSampled == true ? "01" : "00"]) { _, flags in flags }
                .mapValues { value in .attributed(value.description, attributes: [LogPrivacy.public]) }
        }
        let records: @Sendable (String, (any LogHandler)?) -> JSONLogHandler = { [file] label, export in
            var terminal = StreamLogHandler.standardError(label: label)
            terminal.logLevel = .warning
            return JSONLogHandler(
                label: label,
                to: (target == .file ? file : nil, export, interactive ? terminal : nil),
                filter: filter,
                resource: resource,
                trace: keys,
                metadataProvider: provider,
            )
        }
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in ThrottledLogHandler(records(label, nil)) }
        configuration.diagnosticLogger = .custom(diagnostics)
        configuration.diagnosticLogLevel = .warning
        for (variable, value) in stated {
            let trimmed: [Substring] = value.split(separator: "," as Character).map { element in Substring(element.trimmingCharacters(in: .whitespaces)) }
            let reached = trimmed.prefix { element in element != "none" }
            if unsupported[variable].map({ values in !values.isDisjoint(with: reached) }) == true {
                var refusal = diagnostics
                refusal[metadataKey: "environment_key"] = "\(variable, privacy: .public)"
                refusal[metadataKey: "environment_value"] = "\(value, privacy: .private)"
                refusal.warning("Unsupported OpenTelemetry setting ignored")
            }
        }
        let logs = configuration.logs.enabled ? Result { try OTel.makeLoggingBackend(configuration: configuration) } : nil
        let metrics = configuration.metrics.enabled ? Result { try OTel.makeMetricsBackend(configuration: configuration) } : nil
        let traces = configuration.traces.enabled ? Result { try OTel.makeTracingBackend(configuration: configuration) } : nil
        let exported: (factory: @Sendable (String) -> any LogHandler, service: any Service)? = if case .success(let backend)? = logs { backend } else { nil }
        let measured: (factory: any MetricsFactory, service: any Service)? = if case .success(let backend)? = metrics { backend } else { nil }
        let traced: (factory: any Tracer, service: any Service)? = if case .success(let backend)? = traces { backend } else { nil }
        LoggingSystem.bootstrap({ [export = exported?.factory] label, _ in records(label, export?(label)) }, metadataProvider: provider)
        if let measured { MetricsSystem.bootstrap(measured.factory) }
        InstrumentationSystem.bootstrap(SignpostTracer(signposter: OSSignposter(subsystem: identity.identifier, category: .pointsOfInterest), tracer: traced?.factory ?? NoOpTracer()))
        let logger = Logging.Logger(label: String(reflecting: Self.self))
        for case .failure(let error)? in [logs?.map { _ in }, metrics?.map { _ in }, traces?.map { _ in }] { logger.warning("OpenTelemetry signal start failed", error: error) }
        identity.unrecognized.log(to: logger)
        let exports: [any Service] = [exported?.service, measured?.service, traced?.service].compactMap(\.self) + [reloadSettings(identity: identity, filter: filter, reporting: logger)]
        let independent: [any Service] = [measured.map { _ in processUsage(every: configuration.metrics.exportInterval, reporting: logger) }, crashReports(identity: identity, to: logger)]
            .compactMap(\.self)
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = exports.map { service in .init(service: service) }
        let ignored: [ServiceGroupConfiguration.ServiceConfiguration] = independent.map { service in
            .init(service: service, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore)
        }
        return ServiceGroup(configuration: ServiceGroupConfiguration(services: held + ignored, logger: Logging.Logger(label: String(reflecting: ServiceGroup.self))))
    }

    // --- [CONFIGURATION]

    private static func makeOTelConfiguration(from stated: [String: String], identity: AppIdentity, process: ProcessInfo) -> OTel.Configuration {
        let disabled = stated["OTEL_SDK_DISABLED"]?.lowercased() == "true"
        let signals: [(enabled: WritableKeyPath<OTel.Configuration, Bool>, exporter: String)] = [
            (\.logs.enabled, "OTEL_LOGS_EXPORTER"),
            (\.metrics.enabled, "OTEL_METRICS_EXPORTER"),
            (\.traces.enabled, "OTEL_TRACES_EXPORTER"),
        ]
        var configuration = signals.reduce(into: OTel.Configuration.default) { gated, signal in
            let named = stated[signal.exporter]?.split(separator: ",").map { name in name.trimmingCharacters(in: .whitespaces) } ?? []
            gated[keyPath: signal.enabled] = !disabled && !named.isEmpty && !named.contains("none")
        }
        if let endpoint = stated["OTEL_EXPORTER_OTLP_ENDPOINT"] {
            configuration.logs.otlpExporter.endpoint = endpoint
            configuration.metrics.otlpExporter.endpoint = endpoint
            configuration.traces.otlpExporter.endpoint = endpoint
        }
        if let endpoint = stated["OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"] { configuration.logs.otlpExporter.endpoint = endpoint }
        if let endpoint = stated["OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"] { configuration.metrics.otlpExporter.endpoint = endpoint }
        if let endpoint = stated["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"] { configuration.traces.otlpExporter.endpoint = endpoint }
        if let milliseconds = stated["OTEL_METRIC_EXPORT_INTERVAL"].flatMap(Int.init), milliseconds > 0 {
            configuration.metrics.exportInterval = .milliseconds(milliseconds)
        }
        let exporting = configuration.logs.enabled || configuration.metrics.enabled || configuration.traces.enabled
        if exporting {
            let host = HostInfo()
            let attributes: [String: String?] = [
                OTelAttribute.service.version: identity.version,
                OTelAttribute.service.instance.id: UUID().uuidString,
                OTelAttribute.process.pid: String(process.processIdentifier),
                OTelAttribute.process.executable.name: process.processName,
                OTelAttribute.process.runtime.name: "swift",
                OTelAttribute.host.name: process.hostName,
                OTelAttribute.host.id: host.platformUUID[case: \.success]?.uuidString,
                OTelAttribute.host.type: host.product[case: \.success],
                OTelAttribute.host.arch: host.machine[case: \.success],
                OTelAttribute.os.type: "darwin",
                OTelAttribute.os.description: process.operatingSystemVersionString,
                OTelAttribute.os.buildId: host.buildVersion[case: \.success],
                OTelAttribute.os.version: host.productVersion[case: \.success],
            ]
            (configuration.serviceName, configuration.resourceAttributes) = (identity.identifier, attributes.compactMapValues(\.self))
        }
        return configuration
    }

    private static func level(_ text: String, in entry: String, of key: ConfigKey, identity: AppIdentity) -> Logging.Logger.Level? {
        let level = Logging.Logger.Level.allCases.first { level in level.rawValue == text || level.severity.text.lowercased() == text }
        if level == nil {
            let severities = Logging.Logger.Level.allCases.map { level in level.severity.text.lowercased() }.filter { text in Logging.Logger.Level(rawValue: text) == nil }
            identity.unrecognized.add(variable: key.description, value: entry, accepted: Logging.Logger.Level.allCases.map(\.rawValue) + severities)
        }
        return level
    }

    private static func rules(for identity: AppIdentity) -> LogFilter.Rules {
        let (levelKey, filterKey): (ConfigKey, ConfigKey) = ("log.level", "log.filter")
        let scopes = identity.settings.stringArray(forKey: filterKey, default: []).compactMap { entry -> (String, Logging.Logger.Level)? in
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { part in part.trimmingCharacters(in: .whitespaces) }
            let (scope, text) = parts.count == 2 ? (parts[0], parts[1]) : (entry, "")
            return level(text, in: entry, of: filterKey, identity: identity).map { level in (scope, level) }
        }
        return LogFilter.Rules(
            level: identity.settings.string(forKey: levelKey).flatMap { text in level(text, in: text, of: levelKey, identity: identity) } ?? LogFilter.Rules().level,
            scopes: Dictionary(scopes) { _, last in last },
        )
    }

    // --- [SERVICES]

    private static func reloadSettings(identity: AppIdentity, filter: LogFilter, reporting logger: Logging.Logger) -> ClosureService {
        let file = URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist", directoryHint: .notDirectory)
        return ClosureService {
            var known = Set(identity.preferences.keys)
            for await change in FileEvent.events(of: [file]).cancelOnGracefulShutdown() {
                if case .failure(let failure) = change { logger.warning("Settings watch failed", error: failure) }
                known = identity.syncPreferences(previous: known)
                filter.rules = rules(for: identity)
                identity.unrecognized.log(to: logger)
            }
            try await gracefulShutdown()
        }
    }

    private static func crashReports(identity: AppIdentity, to logger: Logging.Logger) -> ClosureService {
        ClosureService {
            let (key, now, encoder): (ConfigKey, Date, JSONEncoder) = ("crashReports.since", .now, JSONLines.encoder())
            let found = DiagnosticReport.reports(since: identity.settings.double(forKey: key).map(Date.init(timeIntervalSince1970:)) ?? now) { report in
                report.kind == .crash && report.isWritten(by: .main)
            }
            identity.store(now.timeIntervalSince1970, forKey: key)
            for report in found.reports {
                let body = Result { try encoder.encode(report) }
                let fields: [String: Logging.Logger.MetadataValue?] = [
                    OTelAttribute.process.pid: .stringConvertible(report.pid),
                    OTelAttribute.file.path: .string(report.url.path(percentEncoded: false)),
                    OTelAttribute.exception.type: report.exception.map { exception in .attributed(exception.type, attributes: [LogPrivacy.public]) },
                    "report": body[case: \.success].map { encoded in .string(String(decoding: encoded, as: UTF8.self)) },
                ]
                logger.critical("Crash report found", error: body[case: \.failure], metadata: fields.compactMapValues(\.self))
            }
            for failure in found.failures { logger.warning("Crash report read failed", error: failure) }
        }
    }

    private static func processUsage(every interval: Duration, reporting logger: Logging.Logger) -> ClosureService {
        ClosureService {
            let processors = Double(ProcessInfo.processInfo.activeProcessorCount)
            let modes = [("user", \ResourceUsage.usage.ri_user_time), ("system", \ResourceUsage.usage.ri_system_time)].map { mode, ticks in
                (
                    time: FloatingPointCounter(label: "process.cpu.time", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "s")]),
                    utilization: Gauge(label: "process.cpu.utilization", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "1")]),
                    ticks: ticks,
                )
            }
            let counts: [(counter: Counter, total: (ResourceUsage.Interval) -> Int64)] = [
                (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "read"), ("unit", "By")]), { spent in spent.count(\.usage.ri_diskio_bytesread) }),
                (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "write"), ("unit", "By")]), { spent in spent.count(\.usage.ri_diskio_byteswritten) }),
                (Counter(label: "process.paging.faults", dimensions: [("unit", "{fault}")]), { spent in spent.count(\.task.pti_faults) }),
                (Counter(label: "process.context_switches", dimensions: [("unit", "{context_switch}")]), { spent in spent.count(\.task.pti_csw) }),
            ]
            let sizes = [("process.memory.usage", \ResourceUsage.usage.ri_resident_size), ("process.memory.virtual", \ResourceUsage.task.pti_virtual_size)].map { label, bytes in
                (gauge: Gauge(label: label, dimensions: [("unit", "By")]), bytes: bytes)
            }
            let threads = Gauge(label: "process.thread.count", dimensions: [("unit", "{thread}")])
            let descriptors = Gauge(label: "process.unix.file_descriptor.count", dimensions: [("unit", "{file_descriptor}")])
            let uptime = Gauge(label: "process.uptime", dimensions: [("unit", "s")])
            var reached: (times: [Duration], counts: [Int64]) = (modes.map { _ in Duration.zero }, counts.map { _ in Int64.zero })
            func record(_ spent: ResourceUsage.Interval) {
                for (index, mode) in modes.enumerated() {
                    let added = max(spent.end.lifetime.measure(mode.ticks) - reached.times[index], .zero)
                    mode.time.increment(by: added / .seconds(1))
                    if spent.duration > .zero { mode.utilization.record(added / spent.duration / processors) }
                    reached.times[index] += added
                }
                for (index, row) in counts.enumerated() {
                    let added = max(row.total(spent.end.lifetime) - reached.counts[index], 0)
                    row.counter.increment(by: added)
                    reached.counts[index] += added
                }
                for (gauge, bytes) in sizes { gauge.record(spent.end[keyPath: bytes]) }
                threads.record(spent.end.task.pti_threadnum)
                descriptors.record(spent.end.descriptors)
                uptime.record(spent.end.lifetime.duration / .seconds(1))
            }
            do {
                var last = try ResourceUsage(of: ProcessInstance.current())
                record(last.lifetime)
                for await _ in AsyncTimerSequence(interval: interval, clock: .continuous).cancelOnGracefulShutdown() {
                    let spent = try ResourceUsage.Interval(since: last)
                    record(spent)
                    last = spent.end
                }
                record(try ResourceUsage.Interval(since: last))
            } catch {
                logger.warning("Process resource usage read failed", error: error)
            }
        }
    }
}
