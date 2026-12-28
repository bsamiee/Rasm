internal import Algorithms
internal import Encoding
public import Files
internal import Foundation
public import Logging
internal import MemberwiseInit
public import OTel
internal import OTelSemanticConventions
internal import Runtime
internal import Subprocess
internal import System
public import os

// --- [TYPES] ---------------------------------------------------------------------------

private struct LogRecord: Encodable {
    private enum CodingKeys: String, CodingKey {
        case timestamp
        case body
        case scope
        case attributes
        case resource
        case severityText = "severity_text"
        case severityNumber = "severity_number"
        case traceID = "trace_id"
        case spanID = "span_id"
        case traceFlags = "trace_flags"
    }

    struct Attribute: Encodable {
        let value: Logging.Logger.MetadataValue

        func encode(to encoder: any Encoder) throws(any Error) {
            var attribute = encoder.singleValueContainer()
            switch value {
            case .string(let text): try attribute.encode(text)
            case .stringConvertible(let scalar as any Encodable) where scalar is Bool || scalar is any BinaryInteger || scalar is any BinaryFloatingPoint: try attribute.encode(scalar)
            case .stringConvertible(let described): try attribute.encode(described.description)
            case .dictionary(let fields): try attribute.encode(fields.mapValues(Self.init))
            case .array(let elements): try attribute.encode(elements.map(Self.init))
            }
        }
    }

    let timestamp: Date
    let severityText: String
    let severityNumber: Int
    let body: String
    let scope: String
    let traceID: Attribute?
    let spanID: Attribute?
    let traceFlags: Attribute?
    let attributes: [String: Attribute]?
    let resource: [String: Attribute]
}

@MemberwiseInit(.public) public struct UnifiedLogSink: Sendable {
    public let isEnabled: @Sendable (OSLogType) -> Bool
    public let write: @Sendable (_ level: OSLogType, _ message: String, _ publicFields: String, _ privateFields: String) -> Void

    public static func system(subsystem: String?, category: String) -> Self {
        let logger = subsystem.map { value in os.Logger(subsystem: value, category: category) } ?? os.Logger()
        return Self(
            isEnabled: { type in logger.isEnabled(type: type) },
            write: { level, message, publicFields, privateFields in
                logger.log(level: level, "\(message, privacy: .public)\(publicFields, privacy: .public)\(privateFields, privacy: .private(mask: .hash))")
            })
    }
}

public struct JSONLogHandler: LogHandler {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var redactionMarker = "<private>"
        public var sourceLocationMinimumLevel: Logging.Logger.Level = .warning
        public var backtraceMinimumLevel: Logging.Logger.Level = .error
        public var errorMaximumCauseDepth = 2
    }

    public var metadata: Logging.Logger.Metadata = [:] { didSet { terminal?.metadata = metadata } }
    public var metadataProvider: Logging.Logger.MetadataProvider?
    private var level: Logging.Logger.Level?
    private var terminal: any LogHandler?
    private let scope: String
    private let file: RotatingFile?
    private let export: any LogHandler?
    private let unified: UnifiedLogSink
    private let filter: LogFilter
    private let resource: [String: LogRecord.Attribute]
    private let trace: OTel.Configuration.LoggingMetadataProviderConfiguration
    private let configuration: Configuration
    private let encoder = JSONEncoder(
        outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601,
        nonConformingFloatEncodingStrategy: .convertToString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"))

    public init(
        label: String, to sinks: (file: RotatingFile?, export: any LogHandler?, terminal: any LogHandler?), filter: LogFilter, resource: Logging.Logger.Metadata = [:],
        trace: OTel.Configuration.LoggingMetadataProviderConfiguration = .default, metadataProvider: Logging.Logger.MetadataProvider? = nil, configuration: Configuration = .init(),
        unifiedLog: @Sendable (_ subsystem: String?, _ category: String) -> UnifiedLogSink = UnifiedLogSink.system
    ) {
        (scope, (file, export, terminal), self.filter, self.trace, self.metadataProvider, self.configuration) = (label, sinks, filter, trace, metadataProvider, configuration)
        self.resource = resource.mapValues(LogRecord.Attribute.init)
        unified = unifiedLog(resource[OTelAttribute.service.name]?.description, label)
    }

    public var logLevel: Logging.Logger.Level {
        get {
            let recorded = level ?? filter.level(for: scope)
            return Logging.Logger.Level.allCases.first { candidate in candidate >= recorded || unified.isEnabled(candidate.logType) } ?? recorded
        }
        set { level = newValue }
    }

    public subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public func log(event: LogEvent) {
        func write(_ attributes: Logging.Logger.Metadata) {
            let fields = attributes.sorted { first, second in first.key < second.key }.lazy.map { (text: " \($0.key)=\($0.value)", privacy: LogPrivacy.of($0.value)) }
            let (visible, masked) = fields.partitioned { $0.privacy == .private }
            unified.write(event.level.logType, event.message.description, visible.lazy.map(\.text).joined(), masked.lazy.map(\.text).joined())
        }
        let sinks: [(enabled: Bool, emit: (Logging.Logger.Metadata) -> Void)] = [
            (unified.isEnabled(event.level.logType), write), ((level ?? filter.level(for: scope)) <= event.level, { record(event, attributes: $0, at: .now) })
        ]
        lazy var attributes = [metadataProvider?.get() ?? [:], event.metadata ?? [:], event.attributes(configuration: configuration)].reduce(metadata) { merged, next in
            merged.merging(next) { _, last in last }
        }
        sinks.lazy.filter(\.enabled).forEach { sink in sink.emit(attributes) }
    }

    private func record(_ event: LogEvent, attributes: consuming Logging.Logger.Metadata, at now: Date) {
        let record = LogRecord(
            timestamp: now, severityText: event.level.severity.text, severityNumber: event.level.severity.number, body: event.message.description, scope: scope,
            traceID: attributes.removeValue(forKey: trace.traceIDKey).map(LogRecord.Attribute.init), spanID: attributes.removeValue(forKey: trace.spanIDKey).map(LogRecord.Attribute.init),
            traceFlags: attributes.removeValue(forKey: trace.traceFlagsKey).map(LogRecord.Attribute.init), attributes: attributes.isEmpty ? nil : attributes.mapValues(LogRecord.Attribute.init),
            resource: resource)
        func accepting(_ sink: (any LogHandler)?) -> (any LogHandler)? { sink.flatMap { sink in sink.logLevel <= event.level ? sink : nil } }
        func exported() -> LogEvent {
            var copy = event
            copy.error = nil
            copy.metadata = attributes.mapValues { value in
                switch LogPrivacy.of(value) {
                case .public: value
                case .private: .string(configuration.redactionMarker)
                }
            }
            return copy
        }
        accepting(terminal)?.log(event: event)
        accepting(export)?.log(event: exported())
        let reported = file?.failure != nil
        do {
            let line = try encoder.encodeLine(record)
            switch file {
            case let file?: try file.append(line, at: now)
            case nil: try FileDescriptor.standardError.writeAll(line)
            }
        } catch {
            (reported ? nil : StreamLogHandler.standardError(label: scope))?.log(
                event: LogEvent(level: .error, message: "Log record append failed", error: error, metadata: nil, source: event.source, file: event.file, function: event.function, line: event.line))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Error {
    func loggedCauses(maximumDepth: Int = 2) -> [ErrorCause] {
        causes(maximumDepth: maximumDepth) { error in (error as? SubprocessError).map { failure in [failure.underlyingError].compactMap(\.self) } ?? error.underlyingErrors }
    }
}

extension ErrorCause { var identity: (domain: String, name: String) { ((error as NSError).domain, (error as? any DomainError)?.reason.name ?? String((error as NSError).code)) } }

extension Logging.Logger.Level {
    var severity: (text: String, number: Int) {
        switch self {
        case .trace: ("TRACE", 1)
        case .debug: ("DEBUG", 5)
        case .info: ("INFO", 9)
        case .notice: ("INFO", 10)
        case .warning: ("WARN", 13)
        case .error: ("ERROR", 17)
        case .critical: ("FATAL", 21)
        }
    }

    var logType: OSLogType {
        switch self {
        case .trace, .debug: .debug
        case .info: .info
        case .notice: .default
        case .warning, .error: .error
        case .critical: .fault
        }
    }
}

extension LogEvent {
    func attributes(configuration: JSONLogHandler.Configuration = .init()) -> Logging.Logger.Metadata {
        let location: Logging.Logger.Metadata =
            level >= configuration.sourceLocationMinimumLevel
            ? [
                OTelAttribute.code.file.path: .attributed(file, attributes: [LogPrivacy.public]), OTelAttribute.code.function.name: .attributed(function, attributes: [LogPrivacy.public]),
                OTelAttribute.code.line.number: .stringConvertible(line)
            ] : [:]
        return error.map { error in
            let logged = error.loggedCauses(maximumDepth: configuration.errorMaximumCauseDepth)
            let causes = logged.dropFirst().map { cause in "Caused by \(cause.identity.domain) \(cause.identity.name): \(cause.message)" }
            let stack = causes + (level >= configuration.backtraceMinimumLevel ? backtraceDescriptions() : [])
            let exception: [String: Logging.Logger.MetadataValue?] = [
                OTelAttribute.exception.type: .attributed(String(reflecting: type(of: error)), attributes: [LogPrivacy.public]),
                OTelAttribute.exception.message: .attributed(logged[0].message, attributes: [LogPrivacy.public]),
                OTelAttribute.exception.stacktrace: stack.isEmpty ? nil : .attributed(stack.joined(separator: "\n"), attributes: [LogPrivacy.public])
            ]
            return location.merging(exception.compactMapValues(\.self)) { _, stated in stated }
        } ?? location
    }

    private func backtraceDescriptions() -> [String] {
        do {
            let backtrace = try Backtrace.capture(images: ImageMap.capture())
            return backtrace.frames.map(\.description)
                + (backtrace.images.map { images in images[RangeSet(backtrace.frames.compactMap { frame in images.indexOfImage(at: frame.adjustedProgramCounter) }, within: images)].map(\.description)
                } ?? [])
        } catch { return ["Backtrace capture failed: \(error)"] }
    }
}
