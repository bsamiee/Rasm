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
internal import Synchronization
internal import System
public import os

// --- [TYPES] ---------------------------------------------------------------------------

public enum LogPrivacy: Int64, Logging.Logger.MetadataValueAttributes.Attribute {
    case `private`
    case `public`

    static func of(_ value: Logging.Logger.MetadataValue) -> Self {
        switch (value.attributes[Self.self], value) {
        case (let policy?, _): policy
        case (nil, .stringConvertible(is Bool)), (nil, .stringConvertible(is any BinaryInteger)), (nil, .stringConvertible(is any BinaryFloatingPoint)): .public
        case (nil, .array(let values)): values.allSatisfy { of($0) == .public } ? .public : .private
        case (nil, .dictionary(let fields)): fields.values.allSatisfy { of($0) == .public } ? .public : .private
        case (nil, .string), (nil, .stringConvertible): .private
        }
    }
}

public struct JSONLogHandler: LogHandler {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var redactionMarker = "<private>"
        public var includesPrivateMetadataInFiles = false
        public var sourceLocationMinimumLevel: Logging.Logger.Level = .warning
        public var backtraceMinimumLevel: Logging.Logger.Level = .error
        public var errorMaximumCauseDepth = 2

        fileprivate func mask(_ value: Logging.Logger.MetadataValue) -> Logging.Logger.MetadataValue { LogPrivacy.of(value) == .public ? value : .string(redactionMarker) }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder(
            outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601,
            nonConformingFloatEncodingStrategy: .convertToString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"))
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    private static let standardError = Mutex(
        Result { () throws(Errno) in
            let descriptor = FileDescriptor.standardError
            let prepare: (() throws(Errno) -> Void)? =
                switch try descriptor.stat().type {
                case .fifo, .socket: descriptor.suppressBrokenPipeSignal
                default: nil
                }
            try prepare?()
            return descriptor
        })

    public var metadata: Logging.Logger.Metadata = [:]
    public var metadataProvider: Logging.Logger.MetadataProvider?
    var consoleLevel: Logging.Logger.Level?
    private var level: Logging.Logger.Level?
    private let terminal: (any LogHandler)?
    private let scope: String
    private let file: RotatingFile?
    private let export: any LogHandler?
    private let unified: UnifiedLogSink
    private let filter: LogFilter
    private let resource: (file: [String: LogRecord.Attribute], console: [String: LogRecord.Attribute])
    private let trace: OTel.Configuration.LoggingMetadataProviderConfiguration
    private let configuration: Configuration

    public init(
        label: String, to sinks: (file: RotatingFile?, export: any LogHandler?, terminal: any LogHandler?), filter: LogFilter, resource: Logging.Logger.Metadata = [:],
        trace: OTel.Configuration.LoggingMetadataProviderConfiguration = .default, metadataProvider: Logging.Logger.MetadataProvider? = nil, configuration: Configuration = .init(),
        unifiedLog: @Sendable (_ subsystem: String?, _ category: String) -> UnifiedLogSink = UnifiedLogSink.system
    ) {
        (scope, (file, export, terminal), self.filter, self.trace, self.metadataProvider, self.configuration) = (label, sinks, filter, trace, metadataProvider, configuration)
        self.resource = (resource.mapValues(LogRecord.Attribute.init), resource.mapValues { LogRecord.Attribute(value: configuration.mask($0)) })
        unified = unifiedLog(resource[OTelAttribute.service.name]?.description, label)
    }

    public var logLevel: Logging.Logger.Level {
        get { level ?? lowestAcceptedLevel }
        set { level = newValue }
    }

    private var lowestAcceptedLevel: Logging.Logger.Level {
        let recorded = filter.level(for: scope)
        return Logging.Logger.Level.allCases.first { candidate in candidate >= recorded || unified.isEnabled(candidate.severity.logType) } ?? recorded
    }

    public subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public func log(event: LogEvent) {
        let logType = event.level.severity.logType
        let system = (level ?? .trace) <= event.level && unified.isEnabled(logType) ? unified : nil
        let store = (level ?? filter.level(for: scope)) <= event.level ? record : nil
        lazy var fieldsBySource = [metadataProvider?.get(), event.metadata, event.attributes(configuration: configuration)]
        lazy var attributes = metadata.merging(fieldsBySource.lazy.compactMap(\.self).joined().map { ($0.key, $0.value) }) { _, last in last }
        func text(_ field: Logging.Logger.Metadata.Element) -> String { " \(field.key)=\(field.value)" }
        lazy var fields = attributes.sorted { first, second in first.key < second.key }.partitioned { LogPrivacy.of($0.value) == .private }
        system?.write(logType, event.message.description, fields.0.lazy.map(text).joined(), fields.1.lazy.map(text).joined())
        store?(event, attributes, .now)
    }

    private func record(_ event: LogEvent, attributes: consuming Logging.Logger.Metadata, at now: Date) {
        let traceID = attributes.removeValue(forKey: trace.traceIDKey)
        let spanID = attributes.removeValue(forKey: trace.spanIDKey)
        let traceFlags = attributes.removeValue(forKey: trace.traceFlagsKey)
        func accepting(_ sink: (any LogHandler)?) -> (any LogHandler)? { sink.flatMap { sink in sink.logLevel <= event.level ? sink : nil } }
        lazy var redacted = attributes.mapValues(configuration.mask)
        lazy var forwarded: LogEvent = {
            var copy = event
            copy.error = nil
            copy.metadata = redacted
            return copy
        }()
        accepting(export)?.log(event: forwarded)
        func line(_ fields: Logging.Logger.Metadata, masked: Bool) throws(CodingError) -> Data {
            func identifier(_ value: Logging.Logger.MetadataValue?) -> String? { value.flatMap { !masked || LogPrivacy.of($0) == .public ? $0.description : nil } }
            let record = LogRecord(
                timestamp: now, severityText: event.level.severity.text, severityNumber: event.level.severity.number, body: event.message.description, scope: scope, traceID: identifier(traceID),
                spanID: identifier(spanID), traceFlags: identifier(traceFlags), attributes: fields.isEmpty ? nil : fields.mapValues(LogRecord.Attribute.init),
                resource: masked ? resource.console : resource.file)
            return try Self.encoder.encodeLine(record)
        }
        func writeStandardError(_ fields: Logging.Logger.Metadata) {
            do {
                let data = try line(fields, masked: true)
                _ = try Self.standardError.withLock { stream in try stream.get().writeAll(data) }
            } catch {
                let system = unified.isEnabled(.error) ? unified : nil
                system?.write(.error, "Standard error log write failed", " scope=\(scope)", " \(error)")
            }
        }
        do {
            try file?.append(line(configuration.includesPrivateMetadataInFiles ? attributes : redacted, masked: !configuration.includesPrivateMetadataInFiles), at: now)
            let outputs: [(minimum: Logging.Logger.Level?, write: () -> Void)] = [
                (terminal?.logLevel, { terminal?.log(event: forwarded) }), (file == nil ? .trace : consoleLevel, { writeStandardError(redacted) })
            ]
            outputs.lazy.filter { $0.minimum.map { $0 <= event.level } == true }.forEach { $0.write() }
        } catch {
            redacted["log.file.error"] = .array(error.loggedCauses(maximumDepth: configuration.errorMaximumCauseDepth).map { cause in .string(cause.identity.description) })
            writeStandardError(redacted)
        }
    }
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

private struct LogRecord: Encodable {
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
    let traceID: String?
    let spanID: String?
    let traceFlags: String?
    let attributes: [String: Attribute]?
    let resource: [String: Attribute]
}

extension ErrorCause {
    struct Identity: CustomStringConvertible, Hashable, Sendable {
        let parent: Int?
        let domain: String
        let name: String

        var description: String { "\(domain).\(name)" }
    }

    var identity: Identity {
        let value = error as NSError
        return Identity(parent: parent, domain: value.domain, name: (error as? any DomainError)?.reason.name ?? String(value.code))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Logging.Logger.MetadataValue.StringInterpolation {
    public mutating func appendInterpolation(_ value: some Any, privacy: LogPrivacy) { appendInterpolation(value) { attributes in attributes[LogPrivacy.self] = privacy } }
}

extension Error {
    func loggedCauses(maximumDepth: Int) -> [ErrorCause] {
        causes(maximumDepth: maximumDepth) { error in (error as? SubprocessError).map { failure in [failure.underlyingError].compactMap(\.self) } ?? error.underlyingErrors }
    }
}

extension Logging.Logger.Level {
    var severity: (text: String, number: Int, logType: OSLogType, diagnostic: OTel.Configuration.LogLevel) {
        switch self {
        case .trace: ("TRACE", 1, .debug, .trace)
        case .debug: ("DEBUG", 5, .debug, .debug)
        case .info: ("INFO", 9, .info, .info)
        case .notice: ("INFO", 10, .default, .warning)
        case .warning: ("WARN", 13, .error, .warning)
        case .error: ("ERROR", 17, .error, .error)
        case .critical: ("FATAL", 21, .fault, .error)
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
            let causes = logged.dropFirst().lazy.map(\.identity).map { cause in "Caused by \(cause.domain) \(cause.name)" }
            let stack = level >= configuration.backtraceMinimumLevel ? backtraceDescriptions() : []
            let exception: [String: Logging.Logger.MetadataValue?] = [
                OTelAttribute.error.type: .attributed(logged[0].identity.description, attributes: [LogPrivacy.public]),
                OTelAttribute.exception.type: .attributed(String(reflecting: type(of: error)), attributes: [LogPrivacy.public]),
                OTelAttribute.exception.message: .string(logged.map(\.message).joined(separator: "\n")),
                OTelAttribute.exception.stacktrace: causes.isEmpty ? nil : .attributed(causes.joined(separator: "\n"), attributes: [LogPrivacy.public]),
                OTelAttribute.code.stacktrace: stack.isEmpty ? nil : .string(stack.joined(separator: "\n"))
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
