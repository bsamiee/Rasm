internal import AsyncAlgorithms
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

    // --- [STARTUP]

    static func bootstrap(scopes: [Any.Type], identity: AppIdentity, logging: AppLifecycle.LoggingConfiguration) -> Self {
        let process = ProcessInfo.processInfo
        let settings = ExportSettings(environment: process.environment, preferences: identity.preferences)
        let filter = LogFilter(roots: scopes, rules: rules(from: identity.settings, reportUnrecognized: identity.unrecognized.parsed))
        let (records, provider) = makeRecordFactory(identity: identity, filter: filter, consoleLevel: settings.consoleLevel, logging: logging)
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in
            ThrottledLogHandler(records(label, nil, provider), capacity: logging.diagnosticThrottleCapacity, maximumCauseDepth: logging.records.errorMaximumCauseDepth)
        }
        let (backends, interval) = settings.lending(reporting: diagnostics) {
            let effective = settings.exported.isEmpty ? settings : ExportSettings(environment: process.environment)
            effective.refusals.forEach { signal, key in
                diagnostics.warning("OpenTelemetry \(signal.rawValue) export disabled by configuration", metadata: ["environment_key": "\(key, privacy: .public)"])
            }
            var configuration = effective.configuration(
                serviceName: identity.identifier,
                resource: [
                    OTelAttribute.service.version: { identity.version }, OTelAttribute.service.instance.id: { UUID().uuidString }, OTelAttribute.process.pid: { String(process.processIdentifier) },
                    OTelAttribute.process.executable.name: { process.processName }, OTelAttribute.process.runtime.name: { "swift" }, OTelAttribute.host.name: { try? process.nodeName },
                    OTelAttribute.host.id: { try? process.hardwareUUID(waiting: .nanoseconds(1)).uuidString }, OTelAttribute.host.type: { try? process.modelIdentifier },
                    OTelAttribute.host.arch: { try? process.architecture }, OTelAttribute.os.type: { "darwin" }, OTelAttribute.os.description: { process.operatingSystemVersionString },
                    OTelAttribute.os.buildId: { try? process.operatingSystemBuild }, OTelAttribute.os.version: { try? process.operatingSystemProductVersion }
                ])
            configuration.diagnosticLogger = .custom(diagnostics)
            configuration.diagnosticLogLevel =
                switch logging.diagnosticLogLevel {
                case .trace: .trace
                case .debug: .debug
                case .info: .info
                case .notice, .warning: .warning
                case .error, .critical: .error
                }
            let signals = effective.exported.filter(settings.exported.contains)
            let started = makeOTelBackends(
                configuration: configuration, exporting: signals, diagnostics: diagnostics, logs: OTel.makeLoggingBackend, metrics: OTel.makeMetricsBackend, traces: OTel.makeTracingBackend)
            return (started, configuration.metrics.exportInterval)
        }
        LoggingSystem.bootstrap({ [export = backends.logs?.factory] label, metadata in records(label, export?(label), metadata) }, metadataProvider: provider)
        switch backends.metrics {
        case let backend?: MetricsSystem.bootstrap(backend.factory)
        case nil: ()
        }
        InstrumentationSystem.bootstrap(
            SignpostTracer(
                signposter: OSSignposter(subsystem: identity.identifier, category: .pointsOfInterest), tracer: backends.traces?.factory ?? NoOpTracer(), capacity: logging.signpostCacheCapacity))
        let logger = Logging.Logger(label: String(reflecting: Self.self))
        identity.unrecognized.log(to: logger)
        let preferenceFile = URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist")
        let reloader = reloadSettings(
            watching: preferenceFile, changes: identity.changes.stream(bufferingPolicy: .bufferingNewest(1)), filter: filter, reporting: logger, didReload: { identity.unrecognized.log(to: logger) },
            {
                identity.syncPreferences()
                return rules(from: identity.settings, reportUnrecognized: identity.unrecognized.parsed)
            })
        let usage = backends.metrics.map { _ in processUsage(every: interval, detail: logging.processMetrics, reporting: logger) }
        let services: [(any Service)?] = [backends.logs?.service, backends.metrics?.service, backends.traces?.service, usage]
        return Self(services: services.compactMap(\.self), reloader: reloader)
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
        let interactive = file != nil && consoleLevel == nil && isatty(STDERR_FILENO) == 1
        let factory: @Sendable (String, (any LogHandler)?, Logging.Logger.MetadataProvider?) -> JSONLogHandler = { label, export, metadata in
            var terminal = interactive ? StreamLogHandler.standardError(label: label, metadataProvider: nil) : nil
            terminal?.logLevel = logging.terminalLogLevel
            var records = JSONLogHandler(label: label, to: (file, export, terminal), filter: filter, resource: resource, trace: keys, metadataProvider: metadata, configuration: logging.records)
            records.consoleLevel = consoleLevel
            return records
        }
        return (factory, provider)
    }

    static func makeOTelBackends<Logs, Metrics, Traces>(
        configuration: OTel.Configuration, exporting signals: [ExportSignal], diagnostics: Logging.Logger, logs: (OTel.Configuration) throws(any Error) -> Logs,
        metrics: (OTel.Configuration) throws(any Error) -> Metrics, traces: (OTel.Configuration) throws(any Error) -> Traces
    ) -> (logs: Logs?, metrics: Metrics?, traces: Traces?) {
        func start<Backend>(_ signal: ExportSignal, _ build: (OTel.Configuration) throws(any Error) -> Backend) -> Backend? {
            let started: Result<Backend, any Error>? = signals.contains(signal) ? Result { try build(configuration) } : nil
            switch started {
            case .success(let backend)?: return backend
            case .failure(let error)?:
                diagnostics.warning("OpenTelemetry \(signal.rawValue) export could not start", error: error)
                return nil
            case nil: return nil
            }
        }
        return (start(.logs, logs), start(.metrics, metrics), start(.traces, traces))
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
            policy.backups = positive("log.backups").map { count in UInt16(clamping: count) } ?? policy.backups
            return RotatingFile(identity.logs.appending(path: "\(ProcessInfo.processInfo.processName).log", directoryHint: .notDirectory), policy: policy)
        }
    }

    // --- [CONFIGURATION]

    static func rules(from settings: ConfigReader, reportUnrecognized: (ConfigKey, [String], [String]) -> Void) -> LogFilter.Rules {
        let snapshot = settings.snapshot()
        let (levelKey, filterKey): (ConfigKey, ConfigKey) = ("log.level", "log.filter")
        let levels = Dictionary(Logging.Logger.Level.allCases.flatMap { level in [(level.rawValue, level), (level.severity.text.lowercased(), level)] }) { first, _ in first }
        let accepted = levels.keys.sorted()
        func level(_ text: String) -> Logging.Logger.Level? { levels[text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] }

        let stated = snapshot.string(forKey: levelKey)
        let base = stated.flatMap(level)
        reportUnrecognized(levelKey, base == nil ? stated.map { [$0] } ?? [] : [], accepted)
        let scopes = snapshot.stringArray(forKey: filterKey, default: []).filter { !$0.isEmpty }.map { entry -> (entry: String, rule: (String, Logging.Logger.Level)?) in
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { part in part.trimmingCharacters(in: .whitespacesAndNewlines) }
            return switch (parts[0], parts.dropFirst().first.flatMap(level)) {
            case (let scope, let level?) where !scope.isEmpty: (entry, (scope, level))
            case _: (entry, nil)
            }
        }
        reportUnrecognized(filterKey, scopes.compactMap { $0.rule == nil ? $0.entry : nil }, accepted)
        return LogFilter.Rules(level: base ?? LogFilter.Rules().level, scopes: Dictionary(scopes.compactMap(\.rule)) { _, last in last })
    }

    // --- [SERVICES]

    static func reloadSettings(
        watching file: URL, changes: AsyncStream<Void> = AsyncStream { $0.finish() }, filter: LogFilter, reporting logger: Logging.Logger, didReload: @escaping @Sendable () -> Void,
        _ refresh: @escaping @Sendable () -> LogFilter.Rules
    ) -> ClosureService {
        ClosureService {
            let files = FileEvent.events(of: [file]).results().map { change in
                switch change {
                case .failure(let failure): logger.warning("Settings watch failed", error: failure)
                case .success: break
                }
            }
            await merge(files, changes).cancelOnGracefulShutdown().forEach { _ in
                filter.rules = refresh()
                didReload()
            }
            try await gracefulShutdown()
        }
    }

    static func processUsage<Ticks: AsyncSequence & Sendable>(
        every interval: Duration, detail: ProcessMetricsDetail = .basic, reporting logger: Logging.Logger,
        ticks: @escaping @Sendable (Duration) -> Ticks = { AsyncTimerSequence(interval: $0, clock: .suspending) },
        read: @escaping @Sendable (ResourceUsage?) throws(any Error) -> ResourceUsage.Interval = { previous in
            switch previous {
            case let previous?: try ResourceUsage.Interval(since: previous)
            case nil: try ResourceUsage(of: ProcessInstance.current()).lifetime
            }
        }, processors: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> ClosureService where Ticks.Element: Sendable {
        ClosureService {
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
            let memory = Gauge(label: "process.memory.usage", dimensions: [("unit", "By")])
            let extras: (virtual: Gauge, threads: Gauge, descriptors: Gauge, uptime: Gauge)? =
                switch detail {
                case .basic: nil
                case .detailed:
                    (
                        Gauge(label: "process.memory.virtual", dimensions: [("unit", "By")]), Gauge(label: "process.thread.count", dimensions: [("unit", "{thread}")]),
                        Gauge(label: "process.unix.file_descriptor.count", dimensions: [("unit", "{file_descriptor}")]), Gauge(label: "process.uptime", dimensions: [("unit", "s")])
                    )
                }
            func record(_ spent: ResourceUsage.Interval, from previous: (times: [Duration], counts: [Int64])) -> (times: [Duration], counts: [Int64]) {
                let lifetime = spent.end.lifetime
                let nextTimes = zip(modes, previous.times).map { mode, prior in
                    let peak = max(prior, lifetime.measure(mode.ticks))
                    let added = peak - prior
                    mode.time.increment(by: added / .seconds(1))
                    (spent.duration > .zero && processors > 0 ? mode.utilization : nil)?.record(added / spent.duration / Double(processors))
                    return peak
                }
                let nextCounts = zip(counts, previous.counts).map { row, prior in
                    let peak = max(prior, row.total(lifetime))
                    row.counter.increment(by: peak - prior)
                    return peak
                }
                memory.record(spent.end.usage.ri_resident_size)
                extras?.virtual.record(spent.end.task.pti_virtual_size)
                extras?.threads.record(spent.end.task.pti_threadnum)
                extras?.descriptors.record(spent.end.descriptors)
                extras?.uptime.record(lifetime.duration / .seconds(1))
                return (nextTimes, nextCounts)
            }
            do {
                let initial = try read(nil)
                let totals = record(initial, from: (modes.map { _ in .zero }, counts.map { _ in 0 }))
                let (last, reached) = try await ticks(interval).cancelOnGracefulShutdown().reduce((initial.end, totals)) { previous, _ in
                    let spent = try read(previous.0)
                    return (spent.end, record(spent, from: previous.1))
                }
                _ = record(try read(last), from: reached)
            } catch { logger.warning("Process resource usage read failed", error: error) }
            try await gracefulShutdown()
        }
    }
}
