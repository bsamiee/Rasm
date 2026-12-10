import AsyncAlgorithms
import CasePathsCore
public import Configuration
import CoreMetrics
import Encoding
import Files
public import Foundation
import Host
import Instrumentation
public import Logging
import OTel
import OTelSemanticConventions
import Processes
public import ServiceLifecycle
import System
import Tracing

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

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum Telemetry: Sendable {
    // --- [MODELS]

    public struct Configuration: Sendable {
        public let serviceName: String
        public let serviceVersion: String?
        public let logsDirectory: URL
        public let preferences: [AbsoluteConfigKey: ConfigValue]
        public let settings: ConfigReader
        public let registerAccepted: @Sendable (ConfigKey, [String]) -> ConfigKey
        public let reportUnrecognized: @Sendable (_ variable: String, _ value: String, _ accepted: [String]) -> Void
        public let logUnrecognized: @Sendable (Logging.Logger) -> Void
        public let preferencesFile: URL?
        public let syncPreferences: @Sendable (_ previous: Set<AbsoluteConfigKey>) -> Set<AbsoluteConfigKey>
        public let defaultLogRetention: Duration

        public init(
            serviceName: String,
            logsDirectory: URL,
            serviceVersion: String? = nil,
            preferences: [AbsoluteConfigKey: ConfigValue] = [:],
            settings: ConfigReader = ConfigReader(providers: []),
            registerAccepted: @escaping @Sendable (ConfigKey, [String]) -> ConfigKey = { key, _ in key },
            reportUnrecognized: @escaping @Sendable (_ variable: String, _ value: String, _ accepted: [String]) -> Void = { _, _, _ in },
            logUnrecognized: @escaping @Sendable (Logging.Logger) -> Void = { _ in },
            preferencesFile: URL? = nil,
            syncPreferences: @escaping @Sendable (_ previous: Set<AbsoluteConfigKey>) -> Set<AbsoluteConfigKey> = \.self,
            defaultLogRetention: Duration = .seconds(86_400),
        ) {
            self.serviceName = serviceName
            self.serviceVersion = serviceVersion
            self.logsDirectory = logsDirectory
            self.preferences = preferences
            self.settings = settings
            self.registerAccepted = registerAccepted
            self.reportUnrecognized = reportUnrecognized
            self.logUnrecognized = logUnrecognized
            self.preferencesFile = preferencesFile
            self.syncPreferences = syncPreferences
            self.defaultLogRetention = defaultLogRetention
        }
    }

    // --- [BOOTSTRAP]

    public static func bootstrap(scopes: [Any.Type], configuration config: Configuration) -> ServiceGroup {
        let (process, environment) = (ProcessInfo.processInfo, ProcessInfo.processInfo.environment)
        let preferred: [String: String] = config.preferences.reduce(into: [:]) { values, entry in
            guard case .string(let value) = entry.value.content, entry.key.description.hasPrefix("OTEL_") else { return }
            values[entry.key.description] = value
        }
        let stated: [String: String] = preferred.merging(environment) { _, env in env }
        var otelConfiguration = makeOTelConfiguration(from: stated, serviceName: config.serviceName, serviceVersion: config.serviceVersion, preferences: preferred, process: process)
        let filter = LogFilter(roots: scopes, rules: rules(for: config))
        let resource: Logging.Logger.Metadata = [
            OTelAttribute.service.name: .string(config.serviceName),
            OTelAttribute.service.version: config.serviceVersion.map(Logging.Logger.MetadataValue.string),
            OTelAttribute.process.pid: .stringConvertible(process.processIdentifier),
        ]
        .compactMapValues(\.self)
        let positive: (ConfigKey) -> Int? = { key in config.settings.int(forKey: config.registerAccepted(key, ["greater than 0"]), as: Positive.self)?.configInt }
        let size: UInt = positive("log.size").map(UInt.init) ?? 8 << 20
        let retention: Duration = positive("log.age").map { seconds in .seconds(seconds) } ?? config.defaultLogRetention
        let backups: UInt = positive("log.backups").map(UInt.init) ?? 7
        let target = config.settings.string(forKey: config.registerAccepted("log.target", LogTarget.allCases.map(\.rawValue)), as: LogTarget.self, default: .file)
        let file =
            target == .file
            ? RotatingFile(config.logsDirectory.appending(path: "\(process.processName).log", directoryHint: .notDirectory), size: size, age: retention, backups: backups)
            : nil
        let interactive = target == .file && isatty(STDERR_FILENO) == 1
        let keys = OTel.Configuration.LoggingMetadataProviderConfiguration.default
        let span = OTel.makeLoggingMetadataProvider(configuration: keys)
        let provider = Logging.Logger.MetadataProvider {
            let context = span.get()
            guard !context.isEmpty else { return [:] }
            return context.merging([keys.traceFlagsKey: InstrumentationContext.current?.otelIsSampled == true ? "01" : "00"]) { _, flags in flags }
                .mapValues { value in .attributed(value.description, attributes: [LogPrivacy.public]) }
        }
        let records: @Sendable (String, (any LogHandler)?) -> JSONLogHandler = { label, export in
            let terminal: (any LogHandler)? =
                if interactive {
                    {
                        var stream = StreamLogHandler.standardError(label: label)
                        stream.logLevel = .warning
                        return stream
                    }()
                } else {
                    nil
                }
            return JSONLogHandler(
                label: label,
                to: (file, export, terminal),
                filter: filter,
                resource: resource,
                trace: keys,
                metadataProvider: provider,
            )
        }
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in ThrottledLogHandler(records(label, nil)) }
        otelConfiguration.diagnosticLogger = .custom(diagnostics)
        otelConfiguration.diagnosticLogLevel = .warning
        for (variable, blocked) in unsupported {
            guard let value = stated[variable] else { continue }
            let trimmed: [Substring] = value.split(separator: "," as Character).map { element in Substring(element.trimmingCharacters(in: .whitespaces)) }
            let reached = trimmed.prefix { element in element != "none" }
            guard !blocked.isDisjoint(with: reached) else { continue }
            diagnostics.warning(
                "Unsupported OpenTelemetry setting ignored",
                metadata: ["environment_key": "\(variable, privacy: .public)", "environment_value": "\(value, privacy: .private)"],
            )
        }
        let logs = otelConfiguration.logs.enabled ? Result { try OTel.makeLoggingBackend(configuration: otelConfiguration) } : nil
        let metrics = otelConfiguration.metrics.enabled ? Result { try OTel.makeMetricsBackend(configuration: otelConfiguration) } : nil
        let traces = otelConfiguration.traces.enabled ? Result { try OTel.makeTracingBackend(configuration: otelConfiguration) } : nil
        let exported: (factory: @Sendable (String) -> any LogHandler, service: any Service)? = if case .success(let backend)? = logs { backend } else { nil }
        let measured: (factory: any MetricsFactory, service: any Service)? = if case .success(let backend)? = metrics { backend } else { nil }
        let traced: (factory: any Tracer, service: any Service)? = if case .success(let backend)? = traces { backend } else { nil }
        LoggingSystem.bootstrap({ [export = exported?.factory] label, _ in records(label, export?(label)) }, metadataProvider: provider)
        if let measured { MetricsSystem.bootstrap(measured.factory) }
        InstrumentationSystem.bootstrap(SignpostTracer(signposter: OSSignposter(subsystem: config.serviceName, category: .pointsOfInterest), tracer: traced?.factory ?? NoOpTracer()))
        let logger = Logging.Logger(label: String(reflecting: Self.self))
        for case .failure(let error)? in [logs?.map { _ in }, metrics?.map { _ in }, traces?.map { _ in }] { logger.warning("OpenTelemetry signal start failed", error: error) }
        config.logUnrecognized(logger)
        let reloader: (any Service)? = config.preferencesFile.map { file in reloadSettings(file: file, configuration: config, filter: filter, reporting: logger) }
        let exports: [any Service] = [exported?.service, measured?.service, traced?.service, reloader].compactMap(\.self)
        let independent: [any Service] = [measured.map { _ in processUsage(every: otelConfiguration.metrics.exportInterval, reporting: logger) }].compactMap(\.self)
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = exports.map { service in .init(service: service) }
        let ignored: [ServiceGroupConfiguration.ServiceConfiguration] = independent.map { service in
            .init(service: service, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore)
        }
        return ServiceGroup(configuration: ServiceGroupConfiguration(services: held + ignored, logger: Logging.Logger(label: String(reflecting: ServiceGroup.self))))
    }

    // --- [CONFIGURATION]

    static func makeOTelConfiguration(
        from stated: [String: String],
        serviceName: String,
        serviceVersion: String?,
        preferences: [String: String] = [:],
        process: ProcessInfo = .processInfo,
    ) -> OTel.Configuration {
        let disabled = stated["OTEL_SDK_DISABLED"]?.lowercased() == "true"
        let signals: [(enabled: WritableKeyPath<OTel.Configuration, Bool>, exporter: String, endpoint: WritableKeyPath<OTel.Configuration, String>, endpointKey: String)] = [
            (\.logs.enabled, "OTEL_LOGS_EXPORTER", \.logs.otlpExporter.endpoint, "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"),
            (\.metrics.enabled, "OTEL_METRICS_EXPORTER", \.metrics.otlpExporter.endpoint, "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"),
            (\.traces.enabled, "OTEL_TRACES_EXPORTER", \.traces.otlpExporter.endpoint, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"),
        ]
        var configuration = signals.reduce(into: OTel.Configuration.default) { gated, signal in
            let named = stated[signal.exporter]?.split(separator: ",").map { name in name.trimmingCharacters(in: .whitespaces) } ?? []
            gated[keyPath: signal.enabled] = !disabled && !named.isEmpty && !named.contains("none")
            if let endpoint = preferences[signal.endpointKey] ?? preferences["OTEL_EXPORTER_OTLP_ENDPOINT"] {
                gated[keyPath: signal.endpoint] = endpoint
            }
        }
        if preferences["OTEL_LOGS_EXPORTER"]?.split(separator: ",").contains(where: { name in name.trimmingCharacters(in: .whitespaces) == "console" }) == true {
            configuration.logs.exporter = .console
        }
        if let milliseconds = preferences["OTEL_METRIC_EXPORT_INTERVAL"].flatMap(Int.init), milliseconds > 0 {
            configuration.metrics.exportInterval = .milliseconds(milliseconds)
        }
        let exporting = configuration.logs.enabled || configuration.metrics.enabled || configuration.traces.enabled
        if exporting {
            let host = HostInfo()
            let attributes: [String: String?] = [
                OTelAttribute.service.version: serviceVersion,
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
            (configuration.serviceName, configuration.resourceAttributes) = (serviceName, attributes.compactMapValues(\.self))
        }
        return configuration
    }

    private static func level(_ text: String, in entry: String, of key: ConfigKey, configuration: Configuration) -> Logging.Logger.Level? {
        let level = Logging.Logger.Level.allCases.first { level in level.rawValue == text || level.severity.text.lowercased() == text }
        if level == nil {
            let severities = Logging.Logger.Level.allCases.map { level in level.severity.text.lowercased() }.filter { text in Logging.Logger.Level(rawValue: text) == nil }
            configuration.reportUnrecognized(key.description, entry, Logging.Logger.Level.allCases.map(\.rawValue) + severities)
        }
        return level
    }

    static func rules(for configuration: Configuration) -> LogFilter.Rules {
        let (levelKey, filterKey): (ConfigKey, ConfigKey) = ("log.level", "log.filter")
        let scopes = configuration.settings.stringArray(forKey: filterKey, default: []).compactMap { entry -> (String, Logging.Logger.Level)? in
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { part in part.trimmingCharacters(in: .whitespaces) }
            let (scope, text) = parts.count == 2 ? (parts[0], parts[1]) : (entry, "")
            return level(text, in: entry, of: filterKey, configuration: configuration).map { level in (scope, level) }
        }
        return LogFilter.Rules(
            level: configuration.settings.string(forKey: levelKey).flatMap { text in level(text, in: text, of: levelKey, configuration: configuration) } ?? LogFilter.Rules().level,
            scopes: Dictionary(scopes) { _, last in last },
        )
    }

    // --- [SERVICES]

    package static func reloadSettings(file: URL, configuration: Configuration, filter: LogFilter, reporting logger: Logging.Logger) -> ClosureService {
        ClosureService {
            var known = Set(configuration.preferences.keys)
            for await change in FileEvent.events(of: [file]).cancelOnGracefulShutdown() {
                if case .failure(let failure) = change { logger.warning("Settings watch failed", error: failure) }
                known = configuration.syncPreferences(known)
                filter.rules = rules(for: configuration)
                configuration.logUnrecognized(logger)
            }
            try await gracefulShutdown()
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
            func record(_ spent: ResourceUsage.Interval, from previous: (times: [Duration], counts: [Int64])) -> (times: [Duration], counts: [Int64]) {
                let nextTimes = zip(modes, previous.times).map { mode, prior in
                    let added = max(spent.end.lifetime.measure(mode.ticks) - prior, .zero)
                    mode.time.increment(by: added / .seconds(1))
                    if spent.duration > .zero { mode.utilization.record(added / spent.duration / processors) }
                    return prior + added
                }
                let nextCounts = zip(counts, previous.counts).map { row, prior in
                    let added = max(row.total(spent.end.lifetime) - prior, 0)
                    row.counter.increment(by: added)
                    return prior + added
                }
                for (gauge, bytes) in sizes { gauge.record(spent.end[keyPath: bytes]) }
                threads.record(spent.end.task.pti_threadnum)
                descriptors.record(spent.end.descriptors)
                uptime.record(spent.end.lifetime.duration / .seconds(1))
                return (nextTimes, nextCounts)
            }
            do {
                var last = try ResourceUsage(of: ProcessInstance.current())
                var reached = record(last.lifetime, from: (modes.map { _ in .zero }, counts.map { _ in 0 }))
                for await _ in AsyncTimerSequence(interval: interval, clock: .continuous).cancelOnGracefulShutdown() {
                    let spent = try ResourceUsage.Interval(since: last)
                    reached = record(spent, from: reached)
                    last = spent.end
                }
                _ = record(try ResourceUsage.Interval(since: last), from: reached)
            } catch {
                logger.warning("Process resource usage read failed", error: error)
            }
        }
    }
}
