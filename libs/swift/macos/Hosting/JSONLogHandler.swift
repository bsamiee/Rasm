internal import Encoding
package import Files
internal import Foundation
package import Logging
package import OTel
internal import OTelSemanticConventions
internal import Runtime
internal import Subprocess
internal import System
package import os

// --- [MODELS] --------------------------------------------------------------------------

private struct LogRecord: Encodable {
    private enum CodingKeys: String, CodingKey {
        case timestamp, body, scope, attributes, resource
        case severityText = "severity_text"
        case severityNumber = "severity_number"
        case traceID = "trace_id"
        case spanID = "span_id"
        case traceFlags = "trace_flags"
    }

    struct Attribute: Encodable {
        let value: Logging.Logger.MetadataValue

        func encode(to encoder: any Encoder) throws(EncodingError) {
            try EncodingError.converting(value, at: encoder.codingPath) {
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

// --- [SERVICES] ------------------------------------------------------------------------

package struct UnifiedLogSink: Sendable {
    package let isEnabled: @Sendable (OSLogType) -> Bool
    package let write: @Sendable (_ level: OSLogType, _ message: String, _ publicFields: String, _ privateFields: String) -> Void

    package init(isEnabled: @escaping @Sendable (OSLogType) -> Bool, write: @escaping @Sendable (_ level: OSLogType, _ message: String, _ publicFields: String, _ privateFields: String) -> Void) {
        self.isEnabled = isEnabled
        self.write = write
    }

    package static func system(subsystem: String?, category: String) -> Self {
        let logger = subsystem.map { value in os.Logger(subsystem: value, category: category) } ?? os.Logger()
        return Self(
            isEnabled: { type in logger.isEnabled(type: type) },
            write: { level, message, publicFields, privateFields in
                logger.log(level: level, "\(message, privacy: .public)\(publicFields, privacy: .public)\(privateFields, privacy: .private(mask: .hash))")
            })
    }
}

package struct JSONLogHandler: LogHandler {
    // --- [STATE]

    package var metadata: Logging.Logger.Metadata = [:] { didSet { terminal?.metadata = metadata } }
    package var metadataProvider: Logging.Logger.MetadataProvider?
    private var level: Logging.Logger.Level?
    private var terminal: any LogHandler?
    private let scope: String
    private let file: RotatingFile?
    private let export: any LogHandler?
    private let unified: UnifiedLogSink
    private let filter: LogFilter
    private let resource: [String: LogRecord.Attribute]
    private let trace: OTel.Configuration.LoggingMetadataProviderConfiguration
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)

    package init(
        label: String, to sinks: (file: RotatingFile?, export: any LogHandler?, terminal: any LogHandler?), filter: LogFilter, resource: Logging.Logger.Metadata,
        trace: OTel.Configuration.LoggingMetadataProviderConfiguration, metadataProvider: Logging.Logger.MetadataProvider? = nil,
        unifiedLog: @Sendable (_ subsystem: String?, _ category: String) -> UnifiedLogSink = UnifiedLogSink.system
    ) {
        (scope, (file, export, terminal), self.filter, self.trace, self.metadataProvider) = (label, sinks, filter, trace, metadataProvider)
        self.resource = resource.mapValues(LogRecord.Attribute.init)
        unified = unifiedLog(resource[OTelAttribute.service.name]?.description, label)
    }

    package var logLevel: Logging.Logger.Level {
        get {
            let recorded = level ?? filter.level(for: scope)
            return Logging.Logger.Level.allCases.first { candidate in candidate >= recorded || unified.isEnabled(candidate.logType) } ?? recorded
        }
        set { level = newValue }
    }

    package subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    // --- [RECORDS]

    package func log(event: LogEvent) {
        let system = unified.isEnabled(event.level.logType) ? unified : nil
        let stored = (level ?? filter.level(for: scope)) <= event.level ? event : nil
        _ = (system == nil && stored == nil ? nil : event).map { event in
            let attributes = [metadataProvider?.get() ?? [:], event.metadata ?? [:], event.attributes].reduce(into: metadata) { merged, next in merged.merge(next) { _, last in last } }
            _ = system.map { unified in
                let fields = attributes.sorted { first, second in first.key < second.key }.reduce(into: (visible: "", masked: "")) { fields, field in
                    let text = " \(field.key)=\(field.value)"
                    switch LogPrivacy.of(field.value) {
                    case .public: fields.visible += text
                    case .private: fields.masked += text
                    }
                }
                unified.write(event.level.logType, event.message.description, fields.visible, fields.masked)
            }
            _ = stored.map { event in record(event, attributes: attributes, at: .now) }
        }
    }

    private func record(_ event: LogEvent, attributes: consuming Logging.Logger.Metadata, at now: Date) {
        let record = LogRecord(
            timestamp: now, severityText: event.level.severity.text, severityNumber: event.level.severity.number, body: event.message.description, scope: scope,
            traceID: attributes.removeValue(forKey: trace.traceIDKey).map(LogRecord.Attribute.init), spanID: attributes.removeValue(forKey: trace.spanIDKey).map(LogRecord.Attribute.init),
            traceFlags: attributes.removeValue(forKey: trace.traceFlagsKey).map(LogRecord.Attribute.init), attributes: attributes.isEmpty ? nil : attributes.mapValues(LogRecord.Attribute.init),
            resource: resource)
        _ = terminal.flatMap { sink in sink.logLevel <= event.level ? sink : nil }.map { sink in sink.log(event: event) }
        _ = export.flatMap { sink in sink.logLevel <= event.level ? sink : nil }.map { sink in
            var exported = event
            exported.error = nil
            exported.metadata = attributes.mapValues { value in LogPrivacy.of(value) == .public ? value : "<private>" }
            sink.log(event: exported)
        }
        let reported = file?.failure != nil
        do {
            let line = try JSONLines.encode(FiniteFloatEncoder(record), using: encoder)
            switch file {
            case let file?: try file.append(line, at: now)
            case nil: try FileDescriptor.standardError.writeAll(line)
            }
        } catch {
            let fallback = reported ? nil : StreamLogHandler.standardError(label: scope)
            _ = fallback.map { sink in
                sink.log(
                    event: LogEvent(level: .error, message: "Log record append failed", error: error, metadata: nil, source: event.source, file: event.file, function: event.function, line: event.line)
                )
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EncodedError {
    var diagnosticCauses: [Cause] {
        causes(underlying: { node in
            switch node.original {
            case let failure as SubprocessError: [failure.underlyingError].compactMap(\.self)
            default: node.bridged.underlyingErrors
            }
        })
    }
}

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
    private func backtraceDescriptions() -> [String] {
        do {
            let backtrace = try Backtrace.capture(images: ImageMap.capture())
            return backtrace.frames.map(\.description)
                + (backtrace.images.map { images in images[RangeSet(backtrace.frames.compactMap { frame in images.indexOfImage(at: frame.adjustedProgramCounter) }, within: images)].map(\.description)
                } ?? [])
        } catch { return ["Backtrace capture failed: \(error)"] }
    }

    var attributes: Logging.Logger.Metadata {
        let location: Logging.Logger.Metadata =
            level >= .warning
            ? [
                OTelAttribute.code.file.path: .attributed(file, attributes: [LogPrivacy.public]), OTelAttribute.code.function.name: .attributed(function, attributes: [LogPrivacy.public]),
                OTelAttribute.code.line.number: .stringConvertible(line)
            ] : [:]
        return error.map { error in
            let nodes = EncodedError(error: error).diagnosticCauses
            let causes = nodes.dropFirst().map { node in "Caused by \(node.bridged.domain) \(node.bridged.code): \(node.bridged.localizedDescription)" }
            let stack = causes + (level >= .error ? backtraceDescriptions() : [])
            let exception: [String: Logging.Logger.MetadataValue?] = [
                OTelAttribute.exception.type: .attributed(String(reflecting: type(of: error)), attributes: [LogPrivacy.public]),
                OTelAttribute.exception.message: .attributed(
                    type(of: error) is NSError.Type || error is any LocalizedError ? nodes[0].bridged.localizedDescription : String(describing: error), attributes: [LogPrivacy.public]),
                OTelAttribute.exception.stacktrace: stack.isEmpty ? nil : .attributed(stack.joined(separator: "\n"), attributes: [LogPrivacy.public])
            ]
            return location.merging(exception.compactMapValues(\.self)) { _, stated in stated }
        } ?? location
    }
}
