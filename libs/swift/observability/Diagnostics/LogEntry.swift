import AsyncAlgorithms
import Files
package import Foundation
import OSLog
package import Processes
import Security
import Subprocess
import System
import Trust
import os

// --- [MODELS] --------------------------------------------------------------------------

package struct LogEntry: Encodable, Sendable {
    package enum Source: Sendable {
        case process(ProcessInstance)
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

        fileprivate init?(_ level: OSLogEntryLog.Level) {
            guard let known = Self.levels[level] else { return nil }
            self = known
        }

        fileprivate init?(messageType: String) {
            guard let known = Self.messageTypes[messageType] else { return nil }
            self = known
        }

        fileprivate var codes: (level: OSLogEntryLog.Level, logType: OSLogType, messageType: String, streamed: String) {
            switch self {
                case .debug: (.debug, .debug, "Debug", "debug")
                case .info: (.info, .info, "Info", "info")
                case .notice: (.notice, .default, "Default", "default")
                case .error: (.error, .error, "Error", "default")
                case .fault: (.fault, .fault, "Fault", "default")
            }
        }
    }

    package let date: Date
    package let level: Level?
    package let processIdentifier: pid_t
    package let process: String
    package let sender: String
    package let subsystem: String
    package let category: String
    package let composedMessage: String
}

extension LogEntry {
    private init(_ entry: OSLogEntryLog) {
        self.init(
            date: entry.date,
            level: Level(entry.level),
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
        try self.init(
            date: Date(event.decode(String.self, forKey: .timestamp), strategy: Self.timestamp),
            level: event.decodeIfPresent(String.self, forKey: .messageType).flatMap(Level.init(messageType:)),
            processIdentifier: event.decode(pid_t.self, forKey: .processID),
            process: FilePath(event.decode(String.self, forKey: .processImagePath)).lastComponent?.string ?? "",
            sender: FilePath(event.decode(String.self, forKey: .senderImagePath)).lastComponent?.string ?? "",
            subsystem: event.decode(String.self, forKey: .subsystem),
            category: event.decode(String.self, forKey: .category),
            composedMessage: event.decode(String.self, forKey: .eventMessage),
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogEntry.Source {
    fileprivate var subject: String {
        switch self {
            case .process(let instance): instance.rawValue
            case .executable(let url): url.path(percentEncoded: false)
        }
    }

    fileprivate func predicate(levels: [LogEntry.Level]?, containing text: String?) throws(DiagnosticError) -> NSPredicate {
        let image: FilePath? = try Result { () throws(Errno) -> FilePath? in
            switch self {
                case .process(let instance): try instance.executable()
                case .executable(let url): try url.canonical().filePath
            }
        }
        .flatMapError { error in
            [.noSuchProcess, .noSuchFileOrDirectory].contains(error)
                ? .success(nil)
                : .failure(DiagnosticError(subject: subject, reason: .system(error)))
        }
        .get()
        let own: NSPredicate =
            switch self {
                case .process(let instance): NSPredicate(format: "%K == %d", #keyPath(OSLogEntryLog.processIdentifier), instance.pid)
                case .executable(let url): NSPredicate(format: "processImagePath == %@", image?.string ?? url.path(percentEncoded: false))
            }
        let scope: [NSPredicate] = [NSPredicate(format: "type == logEvent"), own]
        let types = NSCompoundPredicate(
            orPredicateWithSubpredicates: (levels ?? [.error, .fault]).map { level in
                NSPredicate(format: "logType == %@", NSNumber(value: level.codes.logType.rawValue))
            }
        )
        let asked: [NSPredicate?] = [
            levels.map { _ in types }, text.map { text in NSPredicate(format: "%K CONTAINS[c] %@", #keyPath(OSLogEntry.composedMessage), text) },
        ]
        guard levels == nil, text == nil else { return NSCompoundPredicate(andPredicateWithSubpredicates: scope + asked.compactMap(\.self)) }
        let signature: CodeSignature? = try Result { () throws(TrustError) -> CodeSignature? in
            try image.flatMap { image throws(TrustError) -> CodeSignature? in try CodeSignature(at: image) }
        }
        .flatMapError { error in
            error.reason == .security(SecurityStatus(errSecCSStaticCodeNotFound), nil)
                ? .success(nil)
                : .failure(DiagnosticError(subject: subject, reason: .trust(error)))
        }
        .get()
        let root: FilePath? = signature.map(\.location.filePath)
        let sender: [NSPredicate] =
            root.map { root in [NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root.string, root.string + "/")] } ?? []
        let subsystem: [NSPredicate] =
            signature?.bundleIdentifier.map { identifier in
                let prefix = identifier + "."
                return [NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), prefix)]
            } ?? []
        return NSCompoundPredicate(andPredicateWithSubpredicates: scope + [NSCompoundPredicate(orPredicateWithSubpredicates: [types] + sender + subsystem)])
    }
}

extension LogEntry {
    // --- [HISTORY]

    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)
    private static let span: TimeInterval = 600

    @concurrent
    package static func history(of source: Source, since: Date, limit: Int, levels: [Level]? = nil, containing text: String? = nil) async throws(DiagnosticError) -> [Self] {
        try await withTaskExecutorPreference(queue) { () throws(DiagnosticError) -> [Self] in
            let matching: NSPredicate = try source.predicate(levels: levels, containing: text)
            let current: ProcessInstance = try Result { () throws(ProcessError) in try ProcessInstance.current() }
                .mapError { error in DiagnosticError(subject: source.subject, reason: .process(error)) }
                .get()
            do {
                let (store, floor): (OSLogStore, Date) =
                    switch source {
                        case .process(let instance) where instance == current: (try OSLogStore(scope: .currentProcessIdentifier), since)
                        case .process(let instance): (try OSLogStore.local(), max(since, Date(timeIntervalSince1970: TimeInterval(instance.started) / TimeInterval(USEC_PER_SEC))))
                        case .executable: (try OSLogStore.local(), since)
                    }
                guard let first: Date = try store.getEntries(at: store.position(date: floor)).first(where: { _ in true })?.date else { return [] }
                let earliest: Date = max(floor, first)
                var found: [Self] = []
                var end: Date?
                while found.count < limit {
                    try Task.checkCancellation()
                    let start: Date = max(earliest, (end ?? .now).addingTimeInterval(-Self.span))
                    let inside = NSCompoundPredicate(andPredicateWithSubpredicates: [matching, NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), start])])
                    let later: [NSPredicate] = end.map { end in [NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), end])] } ?? []
                    let entries = try store.getEntries(at: store.position(date: start), matching: NSCompoundPredicate(orPredicateWithSubpredicates: [inside] + later))
                    found += entries.lazy
                        .prefix { entry in end.map { end in entry.date < end } ?? true }
                        .compactMap { entry in (entry as? OSLogEntryLog).map(Self.init(_:)) }
                        .suffix(limit - found.count)
                        .reversed()
                    guard start > earliest else { break }
                    end = start
                }
                return found
            } catch {
                throw DiagnosticError(subject: source.subject, error)
            }
        }
    }

    // --- [STREAM]

    package static func stream(
        of source: Source,
        levels: [Level]? = nil,
        containing text: String? = nil,
        _ read: (any AsyncSequence<Self, DiagnosticError>) async throws(DiagnosticError) -> Void,
    ) async throws(DiagnosticError) {
        let level: [String] = Level.allCases.first { level in levels?.contains(level) ?? true }.map { level in ["--level", level.codes.streamed] } ?? []
        let format: String = try source.predicate(levels: levels, containing: text).predicateFormat
        let arguments: [String] = ["stream", "--style", "ndjson", "--predicate", format] + level
        let log = Configuration(executable: .path("/usr/bin/log"), arguments: Arguments(arguments))
        let decoder = JSONDecoder()
        let ran = try await Result {
            try await Subprocess.run(log, input: .none, output: .sequence, error: .string(limit: 1 << 20)) { execution in
                defer { try? execution.send(signal: .terminate) }
                try await read(
                    execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).dropFirst()
                        .filter { line in !line.isEmpty }
                        .map { line throws -> Self in try decoder.decode(Self.self, from: Data(line.utf8)) }
                        .mapError { error in DiagnosticError(subject: source.subject, error) }
                )
            }
        }
        .mapError { error in DiagnosticError(subject: source.subject, error) }
        .get()
        switch (ran.terminationStatus, ran.standardError) {
            case (.exited(0), _), (.signaled(SIGTERM), _): break
            case (let status, let standardError):
                throw DiagnosticError(subject: source.subject, reason: .process(ProcessError(subject: source.subject, reason: .exit(status, standardError: standardError))))
        }
    }
}
