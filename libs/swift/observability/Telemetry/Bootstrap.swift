import AsyncAlgorithms
import CasePathsCore
package import Configuration
import CoreMetrics
import Diagnostics
import Encoding
import Files
package import Foundation
import Host
import Instrumentation
import Logging
import OTel
import OTelSemanticConventions
import Processes
package import ServiceLifecycle
import Synchronization
import System
import Tracing

import class os.OSSignpostIntervalState
import struct os.OSSignposter

// --- [TYPES] ---------------------------------------------------------------------------

enum LogTarget: String, CaseIterable {
    case file
    case stderr
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let unsupported: [String: Set<Substring>] = [
    "OTEL_PROPAGATORS": ["baggage", "b3", "b3multi", "jaeger", "xray", "otTrace"],
    "OTEL_TRACES_SAMPLER": ["parentbased_jaeger_remote", "jaeger_remote", "xray"],
]

// --- [MODELS] --------------------------------------------------------------------------

struct Positive: ExpressibleByConfigInt {
    let configInt: Int

    init?(configInt: Int) {
        guard configInt > 0 else { return nil }
        self.configInt = configInt
    }
}

package struct ProgramIdentity: Sendable {
    package static let current = Self()

    package let identifier: String
    package let version: String?
    package let logs: URL
    package let state: URL
    package let settings: ConfigReader
    let stored: MutableInMemoryProvider
    let unrecognized: UnrecognizedSettings

    private init() {
        let identifier: String = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let segments: [Substring] = identifier.split(separator: ".")
        let name: String = segments.last.map(String.init) ?? identifier
        let stored = MutableInMemoryProvider(name: identifier, initialValues: [:])
        let providers: [any ConfigProvider] = [EnvironmentVariablesProvider().prefixKeys(with: ConfigKey([name])), stored]
        let unrecognized = UnrecognizedSettings(raw: ConfigReader(providers: providers))
        let settings = ConfigReader(providers: providers, accessReporter: unrecognized)
        let logs: URL =
            settings.string(forKey: "output.dir").map { path in URL(filePath: path, directoryHint: .isDirectory).appending(components: name, "logs", directoryHint: .isDirectory) }
            ?? URL.libraryDirectory.appending(components: "Logs", identifier, directoryHint: .isDirectory)
        let state: URL =
            settings.string(forKey: "state.dir").map { path in URL(filePath: path, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: identifier, directoryHint: .isDirectory)
        self.init(
            identifier: identifier,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            logs: logs,
            state: state,
            settings: settings,
            stored: stored,
            unrecognized: unrecognized,
        )
        stored.setValues(preferences.mapValues(Optional.some))
    }

    init(identifier: String, version: String?, logs: URL, state: URL, settings: ConfigReader, stored: MutableInMemoryProvider, unrecognized: UnrecognizedSettings) {
        (self.identifier, self.version, self.logs, self.state, self.settings, self.stored, self.unrecognized) = (identifier, version, logs, state, settings, stored, unrecognized)
    }

    package var preferences: [AbsoluteConfigKey: ConfigValue] {
        (UserDefaults.standard.persistentDomain(forName: identifier) ?? [:]).reduce(into: [:]) { values, entry in
            values[AbsoluteConfigKey(ConfigKey(entry.key))] = ConfigValue(propertyList: entry.value)
        }
    }

    package func store(_ value: any Sendable?, forKey key: ConfigKey) {
        UserDefaults.standard.set(value, forKey: key.description)
        stored.setValue(value.flatMap(ConfigValue.init(propertyList:)), forKey: AbsoluteConfigKey(key))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class UnrecognizedSettings: AccessReporter {
    private let raw: ConfigReader
    private let state = Mutex<(reported: Set<String>, pending: [Logging.Logger.Metadata], accepted: [AbsoluteConfigKey: [String]])>(([], [], [:]))

    package init(raw: ConfigReader) { self.raw = raw }

    func key(_ key: ConfigKey, accepting values: [String]) -> ConfigKey {
        state.withLock { state in state.accepted[AbsoluteConfigKey(key)] = values }
        return key
    }

    package func report(_ event: AccessEvent) {
        let (key, mismatch) = (event.metadata.key, event.providerResults.last?.result[case: \.failure])
        guard let failure = mismatch ?? event.conversionError else { return }
        let rule = mismatch == nil ? state.withLock { state in state.accepted[key] } : nil
        add(variable: key.description, value: raw.string(forKey: ConfigKey(key.components)) ?? String(describing: failure), accepted: rule ?? [event.metadata.valueType.rawValue])
    }

    func add(variable: String, value: String, accepted: [String]) {
        state.withLock { state in
            if state.reported.insert(variable).inserted { state.pending.append(["variable": .string(variable), "value": .string(value), "accepted": .string(accepted.joined(separator: ", "))]) }
        }
    }

    func log(to logger: Logging.Logger) {
        for metadata in state.withLock({ state in exchange(&state.pending, with: []) }) {
            logger.warning("Setting value unrecognized, default stands", metadata: metadata)
        }
    }
}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ConfigValue {
    init?(propertyList value: Any) {
        let content: ConfigContent
        switch value {
            case let text as String: content = .string(text)
            case let texts as [String]: content = .stringArray(texts)
            case let data as Data: content = .bytes(Array(data))
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): content = .bool(number.boolValue)
            case let number as NSNumber where CFNumberIsFloatType(number): content = .double(number.doubleValue)
            case let number as NSNumber: content = .int(number.intValue)
            default: return nil
        }
        self.init(content, isSecret: false)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension ProgramIdentity {
    // --- [SETTINGS]

    private func level(_ text: String, in entry: String, of key: ConfigKey) -> Logging.Logger.Level? {
        let level = Logging.Logger.Level.allCases.first { level in level.rawValue == text || level.severity.text.lowercased() == text }
        if level == nil {
            let severities = Logging.Logger.Level.allCases.map { level in level.severity.text.lowercased() }.filter { text in Logging.Logger.Level(rawValue: text) == nil }
            unrecognized.add(variable: key.description, value: entry, accepted: Logging.Logger.Level.allCases.map(\.rawValue) + severities)
        }
        return level
    }

    private func rules() -> LogFilter.Rules {
        let (levelKey, filterKey): (ConfigKey, ConfigKey) = ("log.level", "log.filter")
        let scopes = settings.stringArray(forKey: filterKey, default: []).compactMap { entry in
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { part in part.trimmingCharacters(in: .whitespaces) }
            let (scope, text) = parts.count == 2 ? (parts[0], parts[1]) : (entry, "")
            return level(text, in: entry, of: filterKey).map { level in (scope, level) }
        }
        return LogFilter.Rules(
            level: settings.string(forKey: levelKey).flatMap { text in level(text, in: text, of: levelKey) } ?? LogFilter.Rules().level,
            scopes: Dictionary(scopes) { _, last in last },
        )
    }

    // --- [SERVICES]

    private func reloadSettings(_ filter: LogFilter, reporting logger: Logging.Logger) -> ClosureService {
        let file = URL.libraryDirectory.appending(components: "Preferences", "\(identifier).plist", directoryHint: .notDirectory)
        return ClosureService {
            await cancelWhenGracefulShutdown {
                var known = Set(preferences.keys)
                for await change in FileEvent.events(of: [file]) {
                    if case .failure(let failure) = change { logger.warning("Settings watch failed", error: failure) }
                    let next = preferences
                    stored.setValues(known.subtracting(next.keys).reduce(into: next.mapValues(Optional.some)) { values, removed in values[removed] = .some(nil) })
                    known = Set(next.keys)
                    filter.rules = rules()
                    unrecognized.log(to: logger)
                }
            }
            try await gracefulShutdown()
        }
    }

    private func crashReports(to logger: Logging.Logger) -> ClosureService {
        ClosureService {
            let (key, now, encoder): (ConfigKey, Date, JSONEncoder) = ("crashReports.since", .now, .jsonLines)
            let found = DiagnosticReport.reports(since: settings.double(forKey: key).map(Date.init(timeIntervalSince1970:)) ?? now) { report in
                report.kind == .crash && report.isWritten(by: .main)
            }
            store(now.timeIntervalSince1970, forKey: key)
            for report in found.reports {
                let body = Result { try encoder.encode(report) }
                let fields: [String: Logging.Logger.MetadataValue?] = [
                    OTelAttribute.process.pid: .stringConvertible(report.pid), OTelAttribute.file.path: .string(report.url.path(percentEncoded: false)),
                    OTelAttribute.exception.type: report.exception.map { exception in .attributed(exception.type, attributes: [Privacy.public]) },
                    "report": body[case: \.success].map { encoded in .string(String(decoding: encoded, as: UTF8.self)) },
                ]
                logger.critical("Crash report found", error: body[case: \.failure], metadata: fields.compactMapValues(\.self))
            }
            for failure in found.failures { logger.warning("Crash report read failed", error: failure) }
        }
    }

    private func processUsage(every interval: Duration, reporting logger: Logging.Logger) -> ClosureService {
        ClosureService {
            let processors = Double(ProcessInfo.processInfo.activeProcessorCount)
            let modes = [("user", \ResourceUsage.usage.ri_user_time), ("system", \ResourceUsage.usage.ri_system_time)].map { mode, ticks in
                (
                    time: FloatingPointCounter(label: "process.cpu.time", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "s")]),
                    utilization: Gauge(label: "process.cpu.utilization", dimensions: [(OTelAttribute.cpu.mode, mode), ("unit", "1")]), ticks: ticks,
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
            var reached: (times: [Duration], counts: [Int64]) = (modes.map { _ in Duration.zero }, counts.map { _ in Int64.zero })
            func record(_ spent: ResourceUsage.Interval) {
                for (index, mode) in modes.enumerated() {
                    let added = max(spent.end.lifetime.measure(mode.ticks) - reached.times[index], .zero)
                    mode.time.increment(by: added / .seconds(1))
                    mode.utilization.record(added / spent.duration / processors)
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

    // --- [PROCESS]

    package func telemetry(scopes: [Any.Type], age: Duration? = nil) -> ServiceGroup {
        let (process, environment) = (ProcessInfo.processInfo, ProcessInfo.processInfo.environment)
        let stated: [String: String] = preferences.reduce(into: environment) { stated, entry in
            guard case .string(let value) = entry.value.content, entry.key.description.hasPrefix("OTEL_") else { return }
            stated[entry.key.description] = stated[entry.key.description] ?? value
        }
        let disabled = stated["OTEL_SDK_DISABLED"]?.lowercased() == "true"
        let signals: [(enabled: WritableKeyPath<OTel.Configuration, Bool>, exporter: String)] = [
            (\.logs.enabled, "OTEL_LOGS_EXPORTER"), (\.metrics.enabled, "OTEL_METRICS_EXPORTER"), (\.traces.enabled, "OTEL_TRACES_EXPORTER"),
        ]
        var configuration = signals.reduce(into: OTel.Configuration.default) { gated, signal in
            let named = stated[signal.exporter]?.split(separator: ",").map { name in name.trimmingCharacters(in: .whitespaces) } ?? []
            gated[keyPath: signal.enabled] = !disabled && !named.isEmpty && !named.contains("none")
        }
        if let milliseconds = stated["OTEL_METRIC_EXPORT_INTERVAL"].flatMap({ (text: String) -> Int? in Int(text) }), milliseconds >= 0 {
            configuration.metrics.exportInterval = .milliseconds(milliseconds)
        }
        let exporting: Bool = configuration.logs.enabled || configuration.metrics.enabled || configuration.traces.enabled
        let host: HostInfo? = exporting ? HostInfo() : nil
        if let host {
            let attributes: [String: String?] = [
                OTelAttribute.service.version: version, OTelAttribute.service.instance.id: UUID().uuidString, OTelAttribute.process.pid: String(process.processIdentifier),
                OTelAttribute.process.executable.name: process.processName, OTelAttribute.process.runtime.name: "swift", OTelAttribute.host.name: process.hostName,
                OTelAttribute.host.id: host.platformUUID[case: \.success]?.uuidString, OTelAttribute.host.type: host.product[case: \.success], OTelAttribute.host.arch: host.machine[case: \.success],
                OTelAttribute.os.type: "darwin", OTelAttribute.os.description: process.operatingSystemVersionString, OTelAttribute.os.buildId: host.buildVersion[case: \.success],
                OTelAttribute.os.version: host.productVersion[case: \.success],
            ]
            (configuration.serviceName, configuration.resourceAttributes) = (identifier, attributes.compactMapValues(\.self))
        }
        let filter = LogFilter(roots: scopes, rules: rules())
        let resource: Logging.Logger.Metadata = [
            OTelAttribute.service.name: .string(identifier), OTelAttribute.service.version: version.map(Logging.Logger.MetadataValue.string),
            OTelAttribute.process.pid: .stringConvertible(process.processIdentifier),
        ]
        .compactMapValues(\.self)
        let positive: (ConfigKey) -> Int? = { key in settings.int(forKey: unrecognized.key(key, accepting: ["greater than 0"]), as: Positive.self)?.configInt }
        var file = RotatingFile(logs.appending(path: "\(process.processName).log", directoryHint: .notDirectory))
        file.size = positive("log.size").map { bytes in UInt(bytes) } ?? file.size
        file.age = positive("log.age").map { seconds in .seconds(seconds) } ?? age ?? file.age
        file.backups = positive("log.backups").map { count in UInt(count) } ?? file.backups
        let target = settings.string(forKey: unrecognized.key("log.target", accepting: LogTarget.allCases.map(\.rawValue)), as: LogTarget.self, default: .file)
        let interactive = target == .file && isatty(STDERR_FILENO) == 1
        let keys = OTel.Configuration.LoggingMetadataProviderConfiguration.default
        let span = OTel.makeLoggingMetadataProvider(configuration: keys)
        let provider = Logging.Logger.MetadataProvider {
            let context = span.get()
            guard !context.isEmpty else { return [:] }
            return context.merging([keys.traceFlagsKey: InstrumentationContext.current?.otelIsSampled == true ? "01" : "00"]) { _, flags in flags }
                .mapValues { value in .attributed(value.description, attributes: [Privacy.public]) }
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
        let diagnostics = Logging.Logger(label: String(reflecting: OTel.self)) { label in OnceLogHandler(records(label, nil)) }
        configuration.diagnosticLogger = .custom(diagnostics)
        configuration.diagnosticLogLevel = .warning
        for (variable, value) in stated {
            let reached: ArraySlice<Substring> = value.split(separator: "," as Character).prefix { element in element != "none" }
            let refused = unsupported[variable].map { values in !values.isDisjoint(with: reached) } ?? false
            if refused {
                var refusal = diagnostics
                refusal[metadataKey: "environment_key"] = "\(variable, privacy: .public)"
                refusal[metadataKey: "environment_value"] = "\(value, privacy: .private)"
                refusal.warning("Failed to update configuration from environment")
            }
            guard unsafe (refused ? unsetenv(variable) : setenv(variable, value, 0)) != 0 else { continue }
            diagnostics.warning("Process environment update failed", error: Errno(rawValue: errno), metadata: ["environment_key": "\(variable, privacy: .public)"])
        }
        let logs = configuration.logs.enabled ? Result { try OTel.makeLoggingBackend(configuration: configuration) } : nil
        let metrics = configuration.metrics.enabled ? Result { try OTel.makeMetricsBackend(configuration: configuration) } : nil
        let traces = configuration.traces.enabled ? Result { try OTel.makeTracingBackend(configuration: configuration) } : nil
        let exported: (factory: @Sendable (String) -> any LogHandler, service: any Service)? = if case .success(let backend)? = logs { backend } else { nil }
        let measured: (factory: any MetricsFactory, service: any Service)? = if case .success(let backend)? = metrics { backend } else { nil }
        let traced: (factory: any Tracer, service: any Service)? = if case .success(let backend)? = traces { backend } else { nil }
        LoggingSystem.bootstrap({ [export = exported?.factory] label, _ in records(label, export?(label)) }, metadataProvider: provider)
        if let measured { MetricsSystem.bootstrap(measured.factory) }
        InstrumentationSystem.bootstrap(SignpostTracer(signposter: OSSignposter(subsystem: identifier, category: .pointsOfInterest), tracer: traced?.factory ?? NoOpTracer()))
        let logger = Logging.Logger(label: String(reflecting: ProgramIdentity.self))
        for case .failure(let error)? in [logs?.map { _ in }, metrics?.map { _ in }, traces?.map { _ in }] { logger.warning("OpenTelemetry signal start failed", error: error) }
        let unread: [HostFailure?] = [
            host?.platformUUID[case: \.failure], host?.product[case: \.failure], host?.machine[case: \.failure], host?.buildVersion[case: \.failure], host?.productVersion[case: \.failure],
        ]
        for case let failure? in unread { logger.warning("Host information read failed", error: failure) }
        unrecognized.log(to: logger)
        let exports: [any Service] = [exported?.service, measured?.service, traced?.service].compactMap(\.self) + [reloadSettings(filter, reporting: logger)]
        let independent: [any Service] = [measured.map { _ in processUsage(every: configuration.metrics.exportInterval, reporting: logger) }, crashReports(to: logger)].compactMap(\.self)
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = exports.map { (service: any Service) -> ServiceGroupConfiguration.ServiceConfiguration in .init(service: service) }
        let ignored: [ServiceGroupConfiguration.ServiceConfiguration] = independent.map { (service: any Service) -> ServiceGroupConfiguration.ServiceConfiguration in
            .init(service: service, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore)
        }
        return ServiceGroup(configuration: ServiceGroupConfiguration(services: held + ignored, logger: Logging.Logger(label: String(reflecting: ServiceGroup.self))))
    }
}
