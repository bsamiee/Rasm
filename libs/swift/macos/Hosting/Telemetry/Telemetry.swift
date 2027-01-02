internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Configuration
internal import CoreMetrics
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Host
public import Instrumentation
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

public struct EnvironmentCarrier: Extractor, Injector {
    public init() {}

    public func extract(key: String, from carrier: [String: String]) -> String? { carrier[variable(key)] }
    public func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) { carrier[variable(key)] = value }

    private func variable(_ key: String) -> String {
        let name = String(key.map { character in character.isASCII && (character.isLetter || character.isNumber) ? character : "_" }).uppercased()
        return name.first?.isNumber ?? true ? "_\(name)" : name
    }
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
        @Sendable func readRules() -> LogFilter.Rules { rules(from: identity.settings, reportUnrecognized: identity.unrecognized.parsed) }
        let filter = LogFilter(roots: scopes, rules: readRules())
        let (records, provider) = makeRecordFactory(identity: identity, filter: filter, consoleLevel: settings.consoleLevel, logging: logging)
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in
            ThrottledLogHandler(records(label, nil, provider), capacity: logging.diagnosticThrottleCapacity, maximumCauseDepth: logging.records.errorMaximumCauseDepth)
        }
        func configuration(for effective: ExportSettings) -> OTel.Configuration {
            var configuration = effective.configuration(
                serviceName: identity.identifier,
                resource: [
                    OTelAttribute.service.version: { identity.version }, "service.build": { identity.build }, OTelAttribute.service.instance.id: { UUID().uuidString },
                    OTelAttribute.process.pid: { String(process.processIdentifier) }, OTelAttribute.process.executable.name: { process.processName }, OTelAttribute.process.runtime.name: { "swift" },
                    OTelAttribute.host.name: { try? process.nodeName }, OTelAttribute.host.id: { try? process.hardwareUUID(waiting: logging.hostIdentityTimeout).uuidString },
                    OTelAttribute.host.type: { try? process.modelIdentifier }, OTelAttribute.host.arch: { try? process.architecture }, OTelAttribute.os.type: { "darwin" },
                    OTelAttribute.os.description: { process.operatingSystemVersionString }, OTelAttribute.os.buildId: { try? process.operatingSystemBuild },
                    OTelAttribute.os.version: { try? process.operatingSystemProductVersion }
                ])
            configuration.diagnosticLogger = .custom(diagnostics)
            configuration.diagnosticLogLevel = logging.diagnosticLogLevel.severity.diagnostic
            return configuration
        }
        let backends = settings.lending(reporting: diagnostics) {
            let effective = settings.exported.isEmpty ? settings : ExportSettings(environment: process.environment)
            effective.refusals.forEach { signal, key in
                diagnostics.warning("OpenTelemetry \(signal.rawValue) export disabled by configuration", metadata: ["environment_key": "\(key, privacy: .public)"])
            }
            let signals = effective.exported.filter(settings.exported.contains)
            return makeOTelBackends(
                configuration: configuration(for: effective), exporting: signals, diagnostics: diagnostics, logs: OTel.makeLoggingBackend,
                metrics: { configuration in
                    let backend = try OTel.makeMetricsBackend(configuration: configuration)
                    return (factory: backend.factory, service: backend.service, interval: configuration.metrics.exportInterval)
                }, traces: OTel.makeTracingBackend)
        }
        let export = backends.logs?.factory
        let factory: @Sendable (String, Logging.Logger.MetadataProvider?) -> any LogHandler = { label, metadata in records(label, export?(label), metadata) }
        LoggingSystem.bootstrap(factory, metadataProvider: provider)
        let logger = Logging.Logger(label: String(reflecting: Self.self))
        let usage = backends.metrics.map { backend in
            MetricsSystem.bootstrap(backend.factory)
            return processUsage(every: backend.interval, detail: logging.processMetrics, reporting: logger)
        }
        let tracer: (any Tracer)? = backends.traces?.factory
        InstrumentationSystem.bootstrap(
            SignpostTracer(signposter: OSSignposter(subsystem: identity.identifier, category: .pointsOfInterest), tracer: tracer ?? NoOpTracer(), capacity: logging.signpostCacheCapacity))
        identity.unrecognized.log(to: logger)
        let updates = NotificationCenter.default.signals(of: UserDefaults.self, for: .didChange).map { _ in
            identity.syncPreferences()
            return readRules()
        }
        let reloader = reloadSettings(from: updates, filter: filter) { identity.unrecognized.log(to: logger) }
        let services: [(any Service)?] = [backends.logs?.service, backends.metrics?.service, backends.traces?.service, usage]
        return Self(services: services.compactMap(\.self), reloader: reloader)
    }

    static func makeRecordFactory(
        identity: AppIdentity, filter: LogFilter, consoleLevel: Logging.Logger.Level?, logging: AppLifecycle.LoggingConfiguration
    ) -> (factory: @Sendable (String, (any LogHandler)?, Logging.Logger.MetadataProvider?) -> JSONLogHandler, provider: Logging.Logger.MetadataProvider) {
        let file = makeLogFile(identity: identity, policy: logging.file)
        let resource: Logging.Logger.Metadata = [
            OTelAttribute.service.name: "\(identity.identifier, privacy: .public)", "service.build": identity.build.map { build in "\(build, privacy: .public)" },
            OTelAttribute.service.version: identity.version.map { version in "\(version, privacy: .public)" }, OTelAttribute.process.pid: .stringConvertible(ProcessInfo.processInfo.processIdentifier)
        ].compactMapValues(\.self)
        let keys = OTel.Configuration.LoggingMetadataProviderConfiguration.default
        let span = OTel.makeLoggingMetadataProvider(configuration: keys)
        let provider = Logging.Logger.MetadataProvider {
            span.get().mapKeyedValues { key, value in
                let text = value.description
                let flags = key == keys.traceFlagsKey ? UInt8(text) : nil
                return .attributed(flags.map { CollectionOfOne($0).hexEncodedString() } ?? text, attributes: [LogPrivacy.public])
            }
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
        configuration: @autoclosure () -> OTel.Configuration, exporting signals: [ExportSignal], diagnostics: Logging.Logger, logs: (OTel.Configuration) throws(any Error) -> Logs,
        metrics: (OTel.Configuration) throws(any Error) -> Metrics, traces: (OTel.Configuration) throws(any Error) -> Traces
    ) -> (logs: Logs?, metrics: Metrics?, traces: Traces?) {
        lazy var resolved = configuration()
        func start<Backend>(_ signal: ExportSignal, _ build: (OTel.Configuration) throws(any Error) -> Backend) -> Backend? {
            do { return signals.contains(signal) ? try build(resolved) : nil } catch {
                diagnostics.warning("OpenTelemetry \(signal.rawValue) export could not start", error: error)
                return nil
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

    private static let levels = Dictionary(Logging.Logger.Level.allCases.flatMap { level in [(level.rawValue, level), (level.severity.text.lowercased(), level)] }) { first, _ in first }

    private struct Rule: ExpressibleByConfigString {
        let scope: String
        let level: Logging.Logger.Level
        var description: String { "\(scope)=\(level.rawValue)" }

        init?(configString: String) {
            let fields = configString.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimming(while: \.isWhitespace) }
            switch (fields.first, fields.dropFirst().first.flatMap { Telemetry.levels[$0.lowercased()] }) {
            case (let name?, let level?) where !name.isEmpty: (scope, self.level) = (String(name), level)
            case (_, _): return nil
            }
        }
    }

    static func rules(from settings: ConfigReader, reportUnrecognized: (ConfigKey, [String], [String]) -> Void) -> LogFilter.Rules {
        let snapshot = settings.snapshot()
        let (levelKey, filterKey): (ConfigKey, ConfigKey) = ("log.level", "log.filter")
        let accepted = levels.keys.sorted()
        func level(_ text: some StringProtocol) -> Logging.Logger.Level? { levels[text.trimming(while: \.isWhitespace).lowercased()] }

        let stated = snapshot.string(forKey: levelKey)
        let base = stated.flatMap(level)
        reportUnrecognized(levelKey, base == nil ? stated.map { [$0] } ?? [] : [], accepted)
        let scopes = snapshot.stringArray(forKey: filterKey, default: []).filter { !$0.isEmpty }.map { text in (entry: text, rule: Rule(configString: text)) }
        reportUnrecognized(filterKey, scopes.compactMap { $0.rule == nil ? $0.entry : nil }, accepted)
        return LogFilter.Rules(level: base ?? LogFilter.Rules().level, scopes: Dictionary(scopes.compactMap(\.rule).map { ($0.scope, $0.level) }) { _, last in last })
    }

    // --- [SERVICES]

    static func reloadSettings(from rules: some AsyncSequence<LogFilter.Rules, Never> & Sendable, filter: LogFilter, didReload: @escaping @Sendable () -> Void) -> ClosureService {
        ClosureService {
            await rules.cancelOnGracefulShutdown().forEach { updated in
                filter.rules = updated
                didReload()
            }
            try await gracefulShutdown()
        }
    }

    static func processUsage<Ticks: AsyncSequence & Sendable>(
        every interval: Duration, detail: ProcessMetricsDetail = .basic, reporting logger: Logging.Logger,
        ticks: @escaping @Sendable (Duration) -> Ticks = { AsyncTimerSequence(interval: $0, clock: .suspending) },
        read: @escaping @Sendable (ResourceUsage?) throws(any Error) -> ResourceUsage.Interval = { previous in
            try previous.map { try ResourceUsage.Interval(since: $0) } ?? ResourceUsage(of: ProcessInstance.current()).lifetime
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
                detail == .basic
                ? []
                : [
                    (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "read"), ("unit", "By")]), { $0.count(\.usage.ri_diskio_bytesread) }),
                    (Counter(label: "process.disk.io", dimensions: [(OTelAttribute.disk.io.direction, "write"), ("unit", "By")]), { $0.count(\.usage.ri_diskio_byteswritten) }),
                    (Counter(label: "process.paging.faults", dimensions: [("unit", "{fault}")]), { $0.count(\.task.pti_faults) }),
                    (Counter(label: "process.context_switches", dimensions: [("unit", "{context_switch}")]), { $0.count(\.task.pti_csw) })
                ]
            let memory = Gauge(label: "process.memory.usage", dimensions: [("unit", "By")])
            let extras =
                detail == .basic
                ? nil
                : (
                    virtual: Gauge(label: "process.memory.virtual", dimensions: [("unit", "By")]), threads: Gauge(label: "process.thread.count", dimensions: [("unit", "{thread}")]),
                    descriptors: Gauge(label: "process.unix.file_descriptor.count", dimensions: [("unit", "{file_descriptor}")]), uptime: Gauge(label: "process.uptime", dimensions: [("unit", "s")])
                )
            func record(_ spent: ResourceUsage.Interval, from previous: (times: [Duration], counts: [Int64])) -> (times: [Duration], counts: [Int64]) {
                let lifetime = spent.end.lifetime
                let nextTimes = zip(modes, previous.times).map { mode, prior in max(prior, lifetime.measure(mode.ticks)) }
                let elapsed = zip(nextTimes, previous.times).map { peak, prior in peak - prior }
                zip(modes, elapsed).forEach { mode, added in mode.time.increment(by: added / .seconds(1)) }
                let utilization = spent.duration > .zero && processors > 0 ? elapsed.map { $0 / spent.duration / Double(processors) } : []
                zip(modes, utilization).forEach { mode, fraction in mode.utilization?.record(fraction) }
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
