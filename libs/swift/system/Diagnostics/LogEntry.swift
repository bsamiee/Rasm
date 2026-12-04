package import Foundation
import OSLog
package import Processes
import Security
import Subprocess
import System
import os

// --- [MODELS] --------------------------------------------------------------------------

package struct LogEntry: Encodable, Sendable {
    package enum Source: Sendable {
        case process(pid_t)
        case executable(URL)
    }

    package enum Level: String, CaseIterable, Encodable, Sendable {
        case debug
        case info
        case notice
        case error
        case fault

        private static let levels: [OSLogEntryLog.Level: Self] = Dictionary(uniqueKeysWithValues: allCases.map { level in (level.codes.level, level) })
        private static let messageTypes: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { level in (level.codes.messageType, level) })

        init?(_ level: OSLogEntryLog.Level) {
            guard let known = Self.levels[level] else { return nil }
            self = known
        }

        init?(messageType: String) {
            guard let known = Self.messageTypes[messageType] else { return nil }
            self = known
        }

        var codes: (level: OSLogEntryLog.Level, logType: OSLogType, messageType: String) {
            switch self {
                case .debug: (.debug, .debug, "Debug")
                case .info: (.info, .info, "Info")
                case .notice: (.notice, .default, "Default")
                case .error: (.error, .error, "Error")
                case .fault: (.fault, .fault, "Fault")
            }
        }
    }

    let date: Date
    let level: Level
    let processIdentifier: pid_t
    let process: String
    let sender: String
    let subsystem: String
    let category: String
    let composedMessage: String
}

extension LogEntry {
    init?(_ entry: OSLogEntryLog) {
        guard let level = Level(entry.level) else { return nil }
        self.init(
            date: entry.date,
            level: level,
            processIdentifier: entry.processIdentifier,
            process: entry.process,
            sender: entry.sender,
            subsystem: entry.subsystem,
            category: entry.category,
            composedMessage: entry.composedMessage,
        )
    }
}

extension LogEntry: Decodable {
    private enum Event: String, CodingKey {
        case timestamp
        case messageType
        case processID
        case processImagePath
        case senderImagePath
        case subsystem
        case category
        case eventMessage
    }

    private static let timestamp = Date.ISO8601FormatStyle(dateTimeSeparator: .space, includingFractionalSeconds: true)

    package init(from decoder: any Decoder) throws {
        let event = try decoder.container(keyedBy: Event.self)
        let messageType = try event.decode(String.self, forKey: .messageType)
        guard let level = Level(messageType: messageType) else {
            throw DecodingError.dataCorruptedError(forKey: .messageType, in: event, debugDescription: messageType)
        }
        try self.init(
            date: Date(event.decode(String.self, forKey: .timestamp), strategy: Self.timestamp),
            level: level,
            processIdentifier: event.decode(pid_t.self, forKey: .processID),
            process: NSString(string: event.decode(String.self, forKey: .processImagePath)).lastPathComponent,
            sender: NSString(string: event.decode(String.self, forKey: .senderImagePath)).lastPathComponent,
            subsystem: event.decode(String.self, forKey: .subsystem),
            category: event.decode(String.self, forKey: .category),
            composedMessage: event.decode(String.self, forKey: .eventMessage),
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogEntry.Source {
    var subject: String {
        switch self {
            case .process(let pid): String(pid)
            case .executable(let url): url.path(percentEncoded: false)
        }
    }

    fileprivate func predicate(levels: [LogEntry.Level]?, containing text: String?) throws(ProcessFailure) -> NSPredicate {
        let process: NSPredicate =
            switch self {
                case .process(let pid): NSPredicate(format: "processIdentifier == %d", pid)
                case .executable(let url): NSPredicate(format: "processImagePath == %@", url.path(percentEncoded: false))
            }
        let scope: [NSPredicate] = [NSPredicate(format: "type == logEvent"), process]
        let types = NSCompoundPredicate(
            orPredicateWithSubpredicates: (levels ?? [.error, .fault]).map { (level: LogEntry.Level) -> NSPredicate in
                NSPredicate(format: "logType == %@", NSNumber(value: level.codes.logType.rawValue))
            }
        )
        let asked: [NSPredicate?] = [levels == nil ? nil : types, text.map { (text: String) -> NSPredicate in NSPredicate(format: "composedMessage CONTAINS[c] %@", text) }]
        guard levels == nil, text == nil else { return NSCompoundPredicate(andPredicateWithSubpredicates: scope + asked.compactMap(\.self)) }
        let executable: URL =
            switch self {
                case .process(let pid):
                    try Result { () throws(Errno) in try URL(filePath: ProcessInstance(of: pid).executable().string) }
                        .mapError { (error: Errno) -> ProcessFailure in ProcessFailure(subject: subject, reason: .system(error)) }.get()
                case .executable(let url): url
            }
        var (code, location): (SecStaticCode?, CFURL?) = (nil, nil)
        let created = unsafe SecStaticCodeCreateWithPath(executable as CFURL, [], &code)
        let status = code.map { code in unsafe SecCodeCopyPath(code, [], &location) } ?? created
        guard status == errSecSuccess, let location else {
            throw ProcessFailure(subject: executable.path(percentEncoded: false), reason: .security(ProcessFailure.Status(security: status), nil))
        }
        let path = FilePath((location as URL).path(percentEncoded: false)).string
        let sender = NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", path, path + "/")
        let subsystem = Bundle(url: location as URL)?.bundleIdentifier.map { identifier in NSPredicate(format: "subsystem == %@ OR subsystem BEGINSWITH %@", identifier, identifier + ".") }
        return NSCompoundPredicate(andPredicateWithSubpredicates: scope + [NSCompoundPredicate(orPredicateWithSubpredicates: [types, sender] + [subsystem].compactMap(\.self))])
    }
}

extension LogEntry {
    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)

    @concurrent
    package static func history(of source: Source, since start: Date?, limit: Int, levels: [Level]? = nil, containing text: String? = nil) async throws(ProcessFailure) -> [Self] {
        let clock = ContinuousClock()
        let earliest: Date = start ?? Date.now.addingTimeInterval(-(clock.systemEpoch.duration(to: clock.now) / .seconds(1)))
        return try await withTaskExecutorPreference(queue) { () throws(ProcessFailure) -> [Self] in
            let predicate = try NSCompoundPredicate(
                orPredicateWithSubpredicates: [source.predicate(levels: levels, containing: text), NSPredicate(format: "date < %@", argumentArray: [earliest])]
            )
            do {
                let store: OSLogStore =
                    switch source {
                        case .process(let pid) where pid == getpid(): try OSLogStore(scope: .currentProcessIdentifier)
                        case .process, .executable: try OSLogStore.local()
                    }
                let entries = try store.getEntries(with: .reverse, at: store.position(timeIntervalSinceEnd: 0), matching: predicate)
                let found: [Self] = Array(
                    entries.lazy
                        .prefix { (entry: OSLogEntry) -> Bool in entry.date >= earliest && !Task.isCancelled }
                        .compactMap { (entry: OSLogEntry) -> Self? in (entry as? OSLogEntryLog).flatMap(Self.init(_:)) }
                        .prefix(limit)
                )
                try Task.checkCancellation()
                return found
            } catch {
                throw ProcessFailure(subject: source.subject, error)
            }
        }
    }

    package static func stream(of source: Source, levels: [Level]? = nil, containing text: String? = nil) throws(ProcessFailure) -> some AsyncSequence<Result<Self, ProcessFailure>, Never> & Sendable {
        let included: [String] = [Level.info, .debug].filter { (level: Level) -> Bool in levels?.contains(level) ?? true }.map { (level: Level) -> String in "--\(level.rawValue)" }
        let format: String = try source.predicate(levels: levels, containing: text).predicateFormat
        let log = Configuration(executable: .path("/usr/bin/log"), arguments: Arguments(["stream", "--style", "ndjson", "--predicate", format] + included))
        let (lines, continuation) = AsyncStream<Result<String, ProcessFailure>>.makeStream()
        let reading = Task { () async -> Result<Void, ProcessFailure> in
            await Result { () async throws(ProcessFailure) -> Void in
                try await log.run(input: .none, output: .sequence, error: .string(limit: 1 << 20)) { execution in
                    for try await line in execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])) where line.hasPrefix("{") { continuation.yield(.success(line)) }
                }
            }
        }
        continuation.onTermination = { _ in reading.cancel() }
        Task {
            if case .failure(let error) = await reading.value { continuation.yield(.failure(error)) }
            continuation.finish()
        }
        let decoder = JSONDecoder()
        return lines.map { (read: Result<String, ProcessFailure>) -> Result<Self, ProcessFailure> in
            read.flatMap { (line: String) -> Result<Self, ProcessFailure> in
                Result { () throws(any Error) -> Self in try decoder.decode(Self.self, from: Data(line.utf8)) }
                    .mapError { (error: any Error) -> ProcessFailure in ProcessFailure(subject: source.subject, error) }
            }
        }
    }
}
