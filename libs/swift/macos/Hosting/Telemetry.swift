internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Configuration
internal import CoreMetrics
internal import Darwin
internal import Files
internal import Foundation
internal import Host
internal import Instrumentation
internal import Logging
internal import OTel
internal import OTelSemanticConventions
internal import Processes
internal import ServiceLifecycle
internal import Tracing

internal import struct os.OSSignposter

// --- [TYPES] ---------------------------------------------------------------------------

private enum LogTarget: String, CaseIterable {
    case file
    case stderr
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let unsupported: [String: Set<Substring>] = [
    "OTEL_PROPAGATORS": ["baggage", "b3", "b3multi", "jaeger", "xray", "otTrace"], "OTEL_TRACES_SAMPLER": ["parentbased_jaeger_remote", "jaeger_remote", "xray"]
]

// --- [MODELS] --------------------------------------------------------------------------

private struct Positive: ExpressibleByConfigInt {
    let configInt: Int

    init?(configInt: Int) {
        switch configInt {
        case 1...: self.configInt = configInt
        default: return nil
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

enum Telemetry {
    struct Configuration: Equatable, Sendable {
        var defaultLogFileSize: UInt
        var defaultLogBackups: UInt
        var terminalLogLevel: Logging.Logger.Level
        var diagnosticLogLevel: Logging.Logger.Level
        var diagnosticThrottleCapacity: Int
        var logHandler: JSONLogHandler.Configuration

        init(
            defaultLogFileSize: UInt = AppLifecycle.LoggingConfiguration.defaultMaxFileSize, defaultLogBackups: UInt = AppLifecycle.LoggingConfiguration.defaultBackups,
            terminalLogLevel: Logging.Logger.Level = .warning, diagnosticLogLevel: Logging.Logger.Level = .warning,
            diagnosticThrottleCapacity: Int = AppLifecycle.LoggingConfiguration.defaultDiagnosticThrottleCapacity, logHandler: JSONLogHandler.Configuration = .init()
        ) {
            self.defaultLogFileSize = max(1, defaultLogFileSize)
            self.defaultLogBackups = defaultLogBackups
            self.terminalLogLevel = terminalLogLevel
            self.diagnosticLogLevel = diagnosticLogLevel
            self.diagnosticThrottleCapacity = max(1, diagnosticThrottleCapacity)
            self.logHandler = logHandler
        }

        init(_ logging: AppLifecycle.LoggingConfiguration) {
            self.init(
                defaultLogFileSize: logging.maxFileSize, defaultLogBackups: logging.backups, terminalLogLevel: logging.terminalLogLevel, diagnosticLogLevel: logging.diagnosticLogLevel,
                diagnosticThrottleCapacity: logging.diagnosticThrottleCapacity, logHandler: JSONLogHandler.Configuration(errorMaximumCauseDepth: logging.errorMaximumCauseDepth))
        }
    }

    // --- [BOOTSTRAP]

    static func bootstrap(scopes: [Any.Type], identity: AppIdentity, logRetention: Duration, configuration: Configuration = .init()) -> ServiceGroup {
        let process = ProcessInfo.processInfo
        let preferred = Dictionary(
            identity.preferences.compactMap { entry -> (String, String)? in
                switch entry.value.content {
                case .string(let value) where entry.key.description.hasPrefix("OTEL_"): (entry.key.description, value)
                case _: nil
                }
            }, uniquingKeysWith: { _, last in last })
        let stated = preferred.merging(process.environment) { _, env in env }
        var otelConfiguration = makeOTelConfiguration(from: stated, serviceName: identity.identifier, serviceVersion: identity.version, preferences: preferred, process: process)
        let filter = LogFilter(roots: scopes, rules: rules(from: identity.settings, reportUnrecognized: identity.unrecognized.add(variable:value:accepted:)))
        let file = makeLogFile(identity: identity, processName: process.processName, logRetention: logRetention, configuration: configuration)
        let (records, provider) = makeRecordFactory(
            identity: identity, pid: process.processIdentifier, file: file, filter: filter, interactive: file != nil && isatty(STDERR_FILENO) == 1, configuration: configuration)
        let throttle = ThrottledLogHandler.Configuration(capacity: configuration.diagnosticThrottleCapacity)
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in ThrottledLogHandler(records(label, nil, provider), configuration: throttle) }
        otelConfiguration.diagnosticLogger = .custom(diagnostics)
        otelConfiguration.diagnosticLogLevel =
            switch configuration.diagnosticLogLevel {
            case .trace: .trace
            case .debug: .debug
            case .info: .info
            case .notice, .warning: .warning
            case .error, .critical: .error
            }
        let (logs, metrics, traces, failures) = makeOTelBackends(configuration: otelConfiguration, stated: stated, diagnostics: diagnostics)
        LoggingSystem.bootstrap({ [export = logs?.factory] label, metadata in records(label, export?(label), metadata) }, metadataProvider: provider)
        let installMetrics: (() -> Void)? = metrics.map { backend in { MetricsSystem.bootstrap(backend.factory) } }
        installMetrics?()
        InstrumentationSystem.bootstrap(SignpostTracer(signposter: OSSignposter(subsystem: identity.identifier, category: .pointsOfInterest), tracer: traces?.factory ?? NoOpTracer()))
        let logger = Logging.Logger(label: String(reflecting: Self.self))
        failures.forEach { logger.warning("OpenTelemetry signal start failed", error: $0) }
        identity.unrecognized.log(to: logger)
        let preferenceFile = URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist")
        let reloader = reloadSettings(
            watching: preferenceFile, filter: filter, reporting: logger, didReload: { identity.unrecognized.log(to: logger) },
            {
                identity.syncPreferences()
                return rules(from: identity.settings, reportUnrecognized: identity.unrecognized.add(variable:value:accepted:))
            })
        return makeServiceGroup(
            held: [logs?.service, metrics?.service, traces?.service, reloader].compactMap(\.self),
            independent: metrics.map { _ in [processUsage(every: otelConfiguration.metrics.exportInterval, reporting: logger)] } ?? [])
    }

    private static func makeLogFile(identity: AppIdentity, processName: String, logRetention: Duration, configuration: Configuration) -> RotatingFile? {
        let positive: (ConfigKey) -> Int? = { key in identity.settings.int(forKey: identity.unrecognized.key(key, accepting: ["greater than 0"]), as: Positive.self)?.configInt }
        let size: UInt = positive("log.size").map(UInt.init) ?? configuration.defaultLogFileSize
        let retention: Duration = positive("log.age").map { seconds in .seconds(seconds) } ?? logRetention
        let backups: UInt = positive("log.backups").map(UInt.init) ?? configuration.defaultLogBackups
        let target = identity.settings.string(forKey: identity.unrecognized.key("log.target", accepting: LogTarget.allCases.map(\.rawValue)), as: LogTarget.self, default: .file)
        return target == .file ? RotatingFile(identity.logs.appending(path: "\(processName).log", directoryHint: .notDirectory), policy: .init(size: size, age: retention, backups: backups)) : nil
    }

    private static func makeRecordFactory(
        identity: AppIdentity, pid: Int32, file: RotatingFile?, filter: LogFilter, interactive: Bool, configuration: Configuration
    ) -> (factory: @Sendable (String, (any LogHandler)?, Logging.Logger.MetadataProvider?) -> JSONLogHandler, provider: Logging.Logger.MetadataProvider) {
        let resource: Logging.Logger.Metadata = [
            OTelAttribute.service.name: .string(identity.identifier), OTelAttribute.service.version: identity.version.map(Logging.Logger.MetadataValue.string),
            OTelAttribute.process.pid: .stringConvertible(pid)
        ].compactMapValues(\.self)
        let keys = OTel.Configuration.LoggingMetadataProviderConfiguration.default
        let span = OTel.makeLoggingMetadataProvider(configuration: keys)
        let provider = Logging.Logger.MetadataProvider {
            let context = span.get()
            let flags: Logger.Metadata = context.isEmpty ? [:] : [keys.traceFlagsKey: InstrumentationContext.current?.otelIsSampled == true ? "01" : "00"]
            return context.merging(flags) { _, flags in flags }.mapValues { value in .attributed(value.description, attributes: [LogPrivacy.public]) }
        }
        let factory: @Sendable (String, (any LogHandler)?, Logging.Logger.MetadataProvider?) -> JSONLogHandler = { label, export, metadata in
            var terminal = interactive ? StreamLogHandler.standardError(label: label) : nil
            terminal?.logLevel = configuration.terminalLogLevel
            return JSONLogHandler(label: label, to: (file, export, terminal), filter: filter, resource: resource, trace: keys, metadataProvider: metadata, configuration: configuration.logHandler)
        }
        return (factory, provider)
    }

    private static func makeOTelBackends(
        configuration: OTel.Configuration, stated: [String: String], diagnostics: Logging.Logger
    ) -> (
        logs: (factory: @Sendable (String) -> any LogHandler, service: any Service)?, metrics: (factory: any MetricsFactory, service: any Service)?,
        traces: (factory: any Tracer, service: any Service)?, failures: [any Error],
    ) {
        unsupported.sorted { first, second in first.key < second.key }.compactMap { variable, blocked -> (variable: String, rejected: String)? in
            stated[variable].flatMap { value in
                let reachable = value.split(separator: ",").lazy.map { exporter in Substring(exporter.trimmingCharacters(in: .whitespaces)) }.prefix { $0 != "none" }
                return blocked.isDisjoint(with: reachable) ? nil : (variable, value)
            }
        }.forEach { variable, rejected in
            diagnostics.warning("Unsupported OpenTelemetry setting ignored", metadata: ["environment_key": "\(variable, privacy: .public)", "environment_value": "\(rejected, privacy: .private)"])
        }
        func start<Backend>(_ enabled: Bool, _ build: (OTel.Configuration) throws(any Error) -> Backend) -> (backend: Backend?, failure: (any Error)?) {
            switch enabled ? Result(catching: { try build(configuration) }) : nil {
            case .success(let backend): (backend, nil)
            case .failure(let failure): (nil, failure)
            case nil: (nil, nil)
            }
        }
        let logs = start(configuration.logs.enabled, OTel.makeLoggingBackend)
        let metrics = start(configuration.metrics.enabled, OTel.makeMetricsBackend)
        let traces = start(configuration.traces.enabled, OTel.makeTracingBackend)
        return (logs.backend, metrics.backend, traces.backend, [logs.failure, metrics.failure, traces.failure].compactMap(\.self))
    }

    private static func makeServiceGroup(held: [any Service], independent: [any Service]) -> ServiceGroup {
        let managed: [ServiceGroupConfiguration.ServiceConfiguration] = held.map { service in .init(service: service) }
        let ignored: [ServiceGroupConfiguration.ServiceConfiguration] = independent.map { service in .init(service: service, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore) }
        return ServiceGroup(configuration: ServiceGroupConfiguration(services: managed + ignored, logger: Logging.Logger(label: String(reflecting: ServiceGroup.self))))
    }

    // --- [CONFIGURATION]

    static func makeOTelConfiguration(
        from stated: [String: String], serviceName: String, serviceVersion: String?, preferences: [String: String] = [:], process: ProcessInfo = .processInfo
    ) -> OTel.Configuration {
        let disabled = stated["OTEL_SDK_DISABLED"]?.lowercased() == "true"
        let signals: [(enabled: WritableKeyPath<OTel.Configuration, Bool>, exporter: String, endpoint: WritableKeyPath<OTel.Configuration, String>, endpointKey: String)] = [
            (\.logs.enabled, "OTEL_LOGS_EXPORTER", \.logs.otlpExporter.endpoint, "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"),
            (\.metrics.enabled, "OTEL_METRICS_EXPORTER", \.metrics.otlpExporter.endpoint, "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"),
            (\.traces.enabled, "OTEL_TRACES_EXPORTER", \.traces.otlpExporter.endpoint, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT")
        ]
        var configuration = signals.reduce(into: OTel.Configuration.default) { gated, signal in
            let named = stated[signal.exporter]?.split(separator: ",").map { name in name.trimmingCharacters(in: .whitespaces) } ?? []
            gated[keyPath: signal.enabled] = !disabled && !named.isEmpty && !named.contains("none")
            gated[keyPath: signal.endpoint] = preferences[signal.endpointKey] ?? preferences["OTEL_EXPORTER_OTLP_ENDPOINT"] ?? gated[keyPath: signal.endpoint]
        }
        let console = preferences["OTEL_LOGS_EXPORTER"]?.split(separator: ",").contains { name in name.trimmingCharacters(in: .whitespaces) == "console" } == true
        configuration.logs.exporter = console ? .console : configuration.logs.exporter
        let milliseconds = preferences["OTEL_METRIC_EXPORT_INTERVAL"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        configuration.metrics.exportInterval = milliseconds.map { .milliseconds($0) } ?? configuration.metrics.exportInterval
        let exporting = configuration.logs.enabled || configuration.metrics.enabled || configuration.traces.enabled
        let resource = (exporting ? HostInfo() : nil).map { host in
            let attributes: [String: String?] = [
                OTelAttribute.service.version: serviceVersion, OTelAttribute.service.instance.id: UUID().uuidString, OTelAttribute.process.pid: String(process.processIdentifier),
                OTelAttribute.process.executable.name: process.processName, OTelAttribute.process.runtime.name: "swift", OTelAttribute.host.name: process.hostName,
                OTelAttribute.host.id: host.platformUUID[case: \.success]?.uuidString, OTelAttribute.host.type: host.product[case: \.success], OTelAttribute.host.arch: host.machine[case: \.success],
                OTelAttribute.os.type: "darwin", OTelAttribute.os.description: process.operatingSystemVersionString, OTelAttribute.os.buildId: host.buildVersion[case: \.success],
                OTelAttribute.os.version: host.productVersion[case: \.success]
            ]
            return attributes.compactMapValues(\.self)
        }
        (configuration.serviceName, configuration.resourceAttributes) = resource.map { attributes in (serviceName, attributes) } ?? (configuration.serviceName, configuration.resourceAttributes)
        return configuration
    }

    static func rules(from settings: ConfigReader, reportUnrecognized: (String, String, [String]) -> Void) -> LogFilter.Rules {
        let (levelKey, filterKey): (ConfigKey, ConfigKey) = ("log.level", "log.filter")
        let levels = Logging.Logger.Level.allCases
        let names = levels.map(\.rawValue)
        let accepted = names + levels.map { level in level.severity.text.lowercased() }.filter { !names.contains($0) }
        func level(_ text: String, in entry: String, of key: ConfigKey) -> Logging.Logger.Level? {
            let parsed = levels.first { level in level.rawValue == text || level.severity.text.lowercased() == text }
            switch parsed {
            case .some: return parsed
            case nil:
                reportUnrecognized(key.description, entry, accepted)
                return nil
            }
        }
        let scopes = settings.stringArray(forKey: filterKey, default: []).compactMap { entry -> (String, Logging.Logger.Level)? in
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { part in part.trimmingCharacters(in: .whitespaces) }
            let (scope, text) = parts.count == 2 ? (parts[0], parts[1]) : (entry, "")
            return level(text, in: entry, of: filterKey).map { level in (scope, level) }
        }
        return LogFilter.Rules(
            level: settings.string(forKey: levelKey).flatMap { text in level(text, in: text, of: levelKey) } ?? LogFilter.Rules().level, scopes: Dictionary(scopes) { _, last in last })
    }

    // --- [SERVICES]

    static func reloadSettings(
        watching file: URL, filter: LogFilter, reporting logger: Logging.Logger, didReload: @escaping @Sendable () -> Void, _ refresh: @escaping @Sendable () -> LogFilter.Rules
    ) -> ClosureService {
        ClosureService {
            await FileEvent.events(of: [file]).cancelOnGracefulShutdown().forEach { change in
                let report: (() -> Void)? =
                    switch change {
                    case .failure(let failure): { logger.warning("Settings watch failed", error: failure) }
                    case .success: nil
                    }
                report?()
                filter.rules = refresh()
                didReload()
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
                    utilization: Gauge(label: "process.cpu.utilization", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "1")]), ticks: ticks
                )
            }
            let counts: [(counter: Counter, total: (ResourceUsage.Interval) -> Int64)] = [
                (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "read"), ("unit", "By")]), { spent in spent.count(\.usage.ri_diskio_bytesread) }),
                (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "write"), ("unit", "By")]), { spent in spent.count(\.usage.ri_diskio_byteswritten) }),
                (Counter(label: "process.paging.faults", dimensions: [("unit", "{fault}")]), { spent in spent.count(\.task.pti_faults) }),
                (Counter(label: "process.context_switches", dimensions: [("unit", "{context_switch}")]), { spent in spent.count(\.task.pti_csw) })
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
                    let recordUtilization: (() -> Void)? = spent.duration > .zero ? { mode.utilization.record(added / spent.duration / processors) } : nil
                    recordUtilization?()
                    return prior + added
                }
                let nextCounts = zip(counts, previous.counts).map { row, prior in
                    let added = max(row.total(spent.end.lifetime) - prior, 0)
                    row.counter.increment(by: added)
                    return prior + added
                }
                sizes.forEach { gauge, bytes in gauge.record(spent.end[keyPath: bytes]) }
                threads.record(spent.end.task.pti_threadnum)
                descriptors.record(spent.end.descriptors)
                uptime.record(spent.end.lifetime.duration / .seconds(1))
                return (nextTimes, nextCounts)
            }
            do {
                let initial = try ResourceUsage(of: ProcessInstance.current())
                let totals = record(initial.lifetime, from: (modes.map { _ in .zero }, counts.map { _ in 0 }))
                let (last, reached) = try await AsyncTimerSequence(interval: interval, clock: .continuous).cancelOnGracefulShutdown().reduce((initial, totals)) { previous, _ in
                    let spent = try ResourceUsage.Interval(since: previous.0)
                    return (spent.end, record(spent, from: previous.1))
                }
                _ = record(try ResourceUsage.Interval(since: last), from: reached)
            } catch { logger.warning("Process resource usage read failed", error: error) }
        }
    }
}
