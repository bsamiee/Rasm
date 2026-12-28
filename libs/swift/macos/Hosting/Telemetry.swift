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
internal import System
internal import Tracing

internal import struct os.OSSignposter

// --- [VALUES] --------------------------------------------------------------------------

private let unsupported: [String: Set<Substring>] = [
    "OTEL_PROPAGATORS": ["baggage", "b3", "b3multi", "jaeger", "xray", "otTrace"], "OTEL_TRACES_SAMPLER": ["parentbased_jaeger_remote", "jaeger_remote", "xray"]
]

// --- [TYPES] ---------------------------------------------------------------------------

public enum ProcessMetricsDetail: Equatable, Sendable {
    case basic
    case detailed
}

private enum LogTarget: String, CaseIterable {
    case file
    case stderr
}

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

struct Telemetry: Sendable {
    let services: [any Service]
    let reloader: ClosureService

    // --- [BOOTSTRAP]

    static func bootstrap(scopes: [Any.Type], identity: AppIdentity, logging: AppLifecycle.LoggingConfiguration) -> Self {
        let process = ProcessInfo.processInfo
        let preferred = Dictionary(
            identity.preferences.compactMap { entry -> (String, String)? in
                switch entry.value.content {
                case .string(let value) where entry.key.description.hasPrefix("OTEL_"): (entry.key.description, value)
                case _: nil
                }
            }, uniquingKeysWith: { _, last in last })
        let environment = preferred.merging(process.environment) { _, stated in stated }
        var otelConfiguration = makeOTelConfiguration(from: environment, serviceName: identity.identifier, serviceVersion: identity.version, process: process)
        let filter = LogFilter(roots: scopes, rules: rules(from: identity.settings, reportUnrecognized: identity.unrecognized.add(variable:value:accepted:)))
        let console = otelConfiguration.logs.enabled && environment["OTEL_LOGS_EXPORTER"] == "console"
        let consoleLevel = console ? environment["OTEL_SWIFT_LOG_LEVEL"].flatMap { Logging.Logger.Level(rawValue: $0.lowercased()) } ?? .info : nil
        otelConfiguration.logs.enabled = otelConfiguration.logs.enabled && !console
        let (records, provider) = makeRecordFactory(identity: identity, filter: filter, consoleLevel: consoleLevel, logging: logging)
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in ThrottledLogHandler(records(label, nil, provider), capacity: logging.diagnosticThrottleCapacity) }
        otelConfiguration.diagnosticLogger = .custom(diagnostics)
        otelConfiguration.diagnosticLogLevel =
            switch logging.diagnosticLogLevel {
            case .trace: .trace
            case .debug: .debug
            case .info: .info
            case .notice, .warning: .warning
            case .error, .critical: .error
            }
        let exporting = otelConfiguration.logs.enabled || otelConfiguration.metrics.enabled || otelConfiguration.traces.enabled
        let backends = lending(exporting ? preferred : [:], reporting: diagnostics) { makeOTelBackends(configuration: otelConfiguration, environment: environment, diagnostics: diagnostics) }
        LoggingSystem.bootstrap({ [export = backends.logs?.factory] label, metadata in records(label, export?(label), metadata) }, metadataProvider: provider)
        switch backends.metrics {
        case let backend?: MetricsSystem.bootstrap(backend.factory)
        case nil: ()
        }
        InstrumentationSystem.bootstrap(SignpostTracer(signposter: OSSignposter(subsystem: identity.identifier, category: .pointsOfInterest), tracer: backends.traces?.factory ?? NoOpTracer()))
        let logger = Logging.Logger(label: String(reflecting: Self.self))
        backends.failures.forEach { logger.warning("OpenTelemetry signal start failed", error: $0) }
        identity.unrecognized.log(to: logger)
        let preferenceFile = URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist")
        let reloader = reloadSettings(
            watching: preferenceFile, filter: filter, reporting: logger, didReload: { identity.unrecognized.log(to: logger) },
            {
                identity.syncPreferences()
                return rules(from: identity.settings, reportUnrecognized: identity.unrecognized.add(variable:value:accepted:))
            })
        let usage = backends.metrics.map { _ in processUsage(every: otelConfiguration.metrics.exportInterval, detail: logging.processMetrics, reporting: logger) }
        let services: [(any Service)?] = [backends.logs?.service, backends.metrics?.service, backends.traces?.service, usage]
        return Self(services: services.compactMap(\.self), reloader: reloader)
    }

    private static func makeLogFile(identity: AppIdentity, policy: RotatingFile.Policy) -> RotatingFile? {
        let target = identity.settings.string(forKey: identity.unrecognized.key("log.target", accepting: LogTarget.allCases.map(\.rawValue)), as: LogTarget.self, default: .file)
        switch target {
        case .stderr: return nil
        case .file:
            let positive: (ConfigKey) -> Int? = { key in identity.settings.int(forKey: identity.unrecognized.key(key, accepting: ["greater than 0"]), as: Positive.self)?.configInt }
            var policy = policy
            policy.size = positive("log.size").map(UInt.init) ?? policy.size
            policy.age = positive("log.age").map { seconds in .seconds(seconds) } ?? policy.age
            policy.backups = positive("log.backups").map(UInt.init) ?? policy.backups
            return RotatingFile(identity.logs.appending(path: "\(ProcessInfo.processInfo.processName).log", directoryHint: .notDirectory), policy: policy)
        }
    }

    static func makeRecordFactory(
        identity: AppIdentity, filter: LogFilter, consoleLevel: Logging.Logger.Level?, logging: AppLifecycle.LoggingConfiguration
    ) -> (factory: @Sendable (String, (any LogHandler)?, Logging.Logger.MetadataProvider?) -> JSONLogHandler, provider: Logging.Logger.MetadataProvider) {
        let file = makeLogFile(identity: identity, policy: logging.file)
        let resource: Logging.Logger.Metadata = [
            OTelAttribute.service.name: "\(identity.identifier, privacy: .public)", OTelAttribute.service.version: identity.version.map { version in "\(version, privacy: .public)" },
            OTelAttribute.process.pid: .stringConvertible(ProcessInfo.processInfo.processIdentifier)
        ].compactMapValues(\.self)
        let keys = OTel.Configuration.LoggingMetadataProviderConfiguration.default
        let span = OTel.makeLoggingMetadataProvider(configuration: keys)
        let provider = Logging.Logger.MetadataProvider {
            let context = span.get()
            let flags: Logger.Metadata = context.isEmpty ? [:] : [keys.traceFlagsKey: InstrumentationContext.current?.otelIsSampled == true ? "01" : "00"]
            return context.merging(flags) { _, flags in flags }.mapValues { value in .attributed(value.description, attributes: [LogPrivacy.public]) }
        }
        let handler = JSONLogHandler.Configuration(errorMaximumCauseDepth: logging.errorMaximumCauseDepth)
        let interactive = file != nil && consoleLevel == nil && isatty(STDERR_FILENO) == 1
        let factory: @Sendable (String, (any LogHandler)?, Logging.Logger.MetadataProvider?) -> JSONLogHandler = { label, export, metadata in
            var terminal = interactive ? StreamLogHandler.standardError(label: label, metadataProvider: nil) : nil
            terminal?.logLevel = logging.terminalLogLevel
            var records = JSONLogHandler(label: label, to: (file, export, terminal), filter: filter, resource: resource, trace: keys, metadataProvider: metadata, configuration: handler)
            records.consoleLevel = consoleLevel
            return records
        }
        return (factory, provider)
    }

    private static func makeOTelBackends(
        configuration: OTel.Configuration, environment: [String: String], diagnostics: Logging.Logger
    ) -> (
        logs: (factory: @Sendable (String) -> any LogHandler, service: any Service)?, metrics: (factory: any MetricsFactory, service: any Service)?,
        traces: (factory: any Tracer, service: any Service)?, failures: [any Error],
    ) {
        let refused = (configuration.traces.enabled ? unsupported : [:]).sorted { first, second in first.key < second.key }.compactMap { variable, blocked -> (variable: String, rejected: String)? in
            environment[variable].flatMap { value in
                let reachable = value.split(separator: ",").lazy.map { exporter in Substring(exporter.trimmingCharacters(in: .whitespaces)) }.prefix { $0 != "none" }
                return blocked.isDisjoint(with: reachable) ? nil : (variable, value)
            }
        }
        refused.forEach { variable, rejected in
            diagnostics.warning(
                "Unsupported OpenTelemetry setting stops trace export", metadata: ["environment_key": "\(variable, privacy: .public)", "environment_value": "\(rejected, privacy: .private)"])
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
        let traces = start(configuration.traces.enabled && refused.isEmpty, OTel.makeTracingBackend)
        return (logs.backend, metrics.backend, traces.backend, [logs.failure, metrics.failure, traces.failure].compactMap(\.self))
    }

    // --- [CONFIGURATION]

    static func lending<Value>(_ preferences: [String: String], reporting logger: Logging.Logger? = nil, _ body: () -> Value) -> Value {
        func changed(_ key: String, _ status: Int32) -> Bool {
            let reporter = status == 0 ? nil : logger
            reporter?.warning("OpenTelemetry environment change failed", error: Errno(rawValue: errno), metadata: ["environment_key": "\(key, privacy: .public)"])
            return status == 0
        }
        let lent = preferences.filter { key, value in (unsafe getenv(key) == nil) && changed(key, unsafe setenv(key, value, 0)) }
        defer { lent.keys.forEach { key in _ = changed(key, unsafe unsetenv(key)) } }
        return body()
    }

    static func makeOTelConfiguration(from stated: [String: String], serviceName: String, serviceVersion: String?, process: ProcessInfo = .processInfo) -> OTel.Configuration {
        let disabled = stated["OTEL_SDK_DISABLED"]?.lowercased() == "true"
        let console = stated["OTEL_LOGS_EXPORTER"] == "console"
        func exports(_ signal: String) -> Bool {
            let endpoint: String? = stated["OTEL_EXPORTER_OTLP_\(signal)_ENDPOINT"] ?? stated["OTEL_EXPORTER_OTLP_ENDPOINT"]
            let exporter: String? = stated["OTEL_\(signal)_EXPORTER"] ?? (endpoint == nil ? nil : "otlp")
            return !disabled && exporter == "otlp"
        }
        var configuration = OTel.Configuration.default
        configuration.logs.enabled = exports("LOGS") || console && !disabled
        configuration.metrics.enabled = exports("METRICS")
        configuration.traces.enabled = exports("TRACES")
        configuration.logs.exporter = console ? .console : configuration.logs.exporter
        let milliseconds = stated["OTEL_METRIC_EXPORT_INTERVAL"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        configuration.metrics.exportInterval = milliseconds.map { .milliseconds($0) } ?? configuration.metrics.exportInterval
        let exporting = configuration.logs.enabled && !console || configuration.metrics.enabled || configuration.traces.enabled
        let resource = (exporting ? process : nil).map { process in
            let attributes: [String: String?] = [
                OTelAttribute.service.version: serviceVersion, OTelAttribute.service.instance.id: UUID().uuidString, OTelAttribute.process.pid: String(process.processIdentifier),
                OTelAttribute.process.executable.name: process.processName, OTelAttribute.process.runtime.name: "swift", OTelAttribute.host.name: try? process.nodeName,
                OTelAttribute.host.id: try? process.hardwareUUID.uuidString, OTelAttribute.host.type: try? process.modelIdentifier, OTelAttribute.host.arch: try? process.architecture,
                OTelAttribute.os.type: "darwin", OTelAttribute.os.description: process.operatingSystemVersionString, OTelAttribute.os.buildId: try? process.operatingSystemBuild,
                OTelAttribute.os.version: try? process.operatingSystemProductVersion
            ]
            let named = Set((stated["OTEL_RESOURCE_ATTRIBUTES"] ?? "").split(separator: ",").compactMap { pair in pair.split(separator: "=").first?.trimmingCharacters(in: .whitespaces) })
            return attributes.compactMapValues(\.self).filter { attribute in !named.contains(attribute.key) }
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
            await FileEvent.events(of: [file]).results().cancelOnGracefulShutdown().forEach { change in
                switch change {
                case .failure(let failure): logger.warning("Settings watch failed", error: failure)
                case .success: break
                }
                filter.rules = refresh()
                didReload()
            }
            try await gracefulShutdown()
        }
    }

    static func processUsage(every interval: Duration, detail: ProcessMetricsDetail = .basic, reporting logger: Logging.Logger) -> ClosureService {
        ClosureService {
            let processors = Double(ProcessInfo.processInfo.activeProcessorCount)
            let modes = [("user", \ResourceUsage.usage.ri_user_time), ("system", \ResourceUsage.usage.ri_system_time)].map { mode, ticks in
                (
                    time: FloatingPointCounter(label: "process.cpu.time", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "s")]),
                    utilization: detail == .detailed ? Gauge(label: "process.cpu.utilization", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "1")]) : nil, ticks: ticks
                )
            }
            let counts: [(counter: Counter, total: (ResourceUsage.Interval) -> Int64)] =
                switch detail {
                case .basic: []
                case .detailed:
                    [
                        (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "read"), ("unit", "By")]), { spent in spent.count(\.usage.ri_diskio_bytesread) }),
                        (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "write"), ("unit", "By")]), { spent in spent.count(\.usage.ri_diskio_byteswritten) }),
                        (Counter(label: "process.paging.faults", dimensions: [("unit", "{fault}")]), { spent in spent.count(\.task.pti_faults) }),
                        (Counter(label: "process.context_switches", dimensions: [("unit", "{context_switch}")]), { spent in spent.count(\.task.pti_csw) })
                    ]
                }
            let sizeSpecs =
                switch detail {
                case .basic: [("process.memory.usage", \ResourceUsage.usage.ri_resident_size)]
                case .detailed: [("process.memory.usage", \ResourceUsage.usage.ri_resident_size), ("process.memory.virtual", \ResourceUsage.task.pti_virtual_size)]
                }
            let sizes = sizeSpecs.map { label, bytes in (gauge: Gauge(label: label, dimensions: [("unit", "By")]), bytes: bytes) }
            let recordExtras: (ResourceUsage) -> Void =
                switch detail {
                case .basic: { _ in }
                case .detailed:
                    {
                        let threads = Gauge(label: "process.thread.count", dimensions: [("unit", "{thread}")])
                        let descriptors = Gauge(label: "process.unix.file_descriptor.count", dimensions: [("unit", "{file_descriptor}")])
                        let uptime = Gauge(label: "process.uptime", dimensions: [("unit", "s")])
                        return { usage in
                            threads.record(usage.task.pti_threadnum)
                            descriptors.record(usage.descriptors)
                            uptime.record(usage.lifetime.duration / .seconds(1))
                        }
                    }()
                }
            func record(_ spent: ResourceUsage.Interval, from previous: (times: [Duration], counts: [Int64])) -> (times: [Duration], counts: [Int64]) {
                let nextTimes = zip(modes, previous.times).map { mode, prior in
                    let added = max(spent.end.lifetime.measure(mode.ticks) - prior, .zero)
                    mode.time.increment(by: added / .seconds(1))
                    let recordUtilization: (() -> Void)? = spent.duration > .zero ? mode.utilization.map { gauge in { gauge.record(added / spent.duration / processors) } } : nil
                    recordUtilization?()
                    return prior + added
                }
                let nextCounts = zip(counts, previous.counts).map { row, prior in
                    let added = max(row.total(spent.end.lifetime) - prior, 0)
                    row.counter.increment(by: added)
                    return prior + added
                }
                sizes.forEach { gauge, bytes in gauge.record(spent.end[keyPath: bytes]) }
                recordExtras(spent.end)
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
            try await gracefulShutdown()
        }
    }
}
