internal import AsyncAlgorithms
internal import Dispatch
package import Errors
internal import Files
package import Foundation
internal import OSLog
package import Processes
internal import Subprocess
package import System
internal import os

// --- [MODELS] --------------------------------------------------------------------------

package struct CodeSignatureInfo: Sendable {
    package let location: FilePath
    package let bundleIdentifier: String?

    package init(location: FilePath, bundleIdentifier: String?) {
        (self.location, self.bundleIdentifier) = (location, bundleIdentifier)
    }
}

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

    fileprivate func predicate(
        levels: [LogEntry.Level]?,
        containing text: String?,
        codeSignature: (@Sendable (FilePath) throws(DomainError<DiagnosticReason>) -> CodeSignatureInfo?)?,
    ) throws(DomainError<DiagnosticReason>) -> NSPredicate {
        let image: FilePath?
        do throws(Errno) {
            image =
                switch self {
                    case .process(let instance): try instance.executable()
                    case .executable(let url): try url.canonical().filePath
                }
        } catch  where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) {
            image = nil
        } catch {
            throw DomainError<DiagnosticReason>(subject: subject, reason: .system(error))
        }
        let own: NSPredicate =
            switch self {
                case .process(let instance): NSPredicate(format: "%K == %d", #keyPath(OSLogEntryLog.processIdentifier), instance.pid)
                case .executable(let url): NSPredicate(format: "processImagePath == %@", image?.string ?? url.path(percentEncoded: false))
            }
        let scope: [NSPredicate] = [NSPredicate(format: "type == logEvent"), own]
        let levelPredicate = NSCompoundPredicate(
            orPredicateWithSubpredicates: (levels ?? [.error, .fault]).map { level in
                NSPredicate(format: "logType == %@", NSNumber(value: level.codes.logType.rawValue))
            }
        )
        let asked: [NSPredicate?] = [
            levels.map { _ in levelPredicate }, text.map { text in NSPredicate(format: "%K CONTAINS[c] %@", #keyPath(OSLogEntry.composedMessage), text) },
        ]
        guard levels == nil, text == nil else { return NSCompoundPredicate(andPredicateWithSubpredicates: scope + asked.compactMap(\.self)) }
        let signature = try image.flatMap { path throws(DomainError<DiagnosticReason>) in try codeSignature?(path) }
        let root = signature?.location
        let sender: [NSPredicate] =
            root.map { root in [NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root.string, root.string + "/")] } ?? []
        let subsystem: [NSPredicate] =
            signature?.bundleIdentifier.map { identifier in
                let prefix = identifier + "."
                return [NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), prefix)]
            } ?? []
        return NSCompoundPredicate(andPredicateWithSubpredicates: scope + [NSCompoundPredicate(orPredicateWithSubpredicates: [levelPredicate] + sender + subsystem)])
    }
}

extension LogEntry {
    // --- [HISTORY]

    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)
    private static let span: TimeInterval = 600

    @concurrent
    package static func history(
        of source: Source,
        since: Date,
        limit: Int,
        levels: [Level]? = nil,
        containing text: String? = nil,
        codeSignature: (@Sendable (FilePath) throws(DomainError<DiagnosticReason>) -> CodeSignatureInfo?)? = nil,
    ) async throws(DomainError<DiagnosticReason>) -> [Self] {
        try await withTaskExecutorPreference(queue) { () throws(DomainError<DiagnosticReason>) -> [Self] in
            let matching = try source.predicate(levels: levels, containing: text, codeSignature: codeSignature)
            do {
                let current = try ProcessInstance.current()
                let (store, floor): (OSLogStore, Date) =
                    switch source {
                        case .process(let instance) where instance == current: (try OSLogStore(scope: .currentProcessIdentifier), since)
                        case .process(let instance): (try OSLogStore.local(), max(since, Date(timeIntervalSince1970: TimeInterval(instance.started) / TimeInterval(USEC_PER_SEC))))
                        case .executable: (try OSLogStore.local(), since)
                    }
                guard let first: Date = try store.getEntries(at: store.position(date: floor)).first(where: { _ in true })?.date else { return [] }
                let earliest: Date = max(floor, first)
                let windows = sequence(first: (start: max(earliest, Date.now.addingTimeInterval(-Self.span)), end: Date?.none)) { window in
                    guard window.start > earliest else { return nil }
                    return (max(earliest, window.start.addingTimeInterval(-Self.span)), window.start)
                }
                var found: [Self] = []
                for (start, end) in windows {
                    guard found.count < limit else { break }
                    try Task.checkCancellation()
                    let inside = NSCompoundPredicate(andPredicateWithSubpredicates: [matching, NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), start])])
                    let later: [NSPredicate] = end.map { end in [NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), end])] } ?? []
                    let entries = try store.getEntries(at: store.position(date: start), matching: NSCompoundPredicate(orPredicateWithSubpredicates: [inside] + later))
                    let batch: [Self] = entries.lazy
                        .prefix { entry in end.map { end in entry.date < end } ?? true }
                        .compactMap { entry in (entry as? OSLogEntryLog).map(Self.init(_:)) }
                    found +=
                        batch
                        .suffix(limit - found.count)
                        .reversed()
                }
                return found
            } catch {
                throw DomainError<DiagnosticReason>(subject: source.subject, error)
            }
        }
    }

    // --- [STREAM]

    package static func stream(
        of source: Source,
        levels: [Level]? = nil,
        containing text: String? = nil,
        codeSignature: (@Sendable (FilePath) throws(DomainError<DiagnosticReason>) -> CodeSignatureInfo?)? = nil,
        _ read: (any AsyncSequence<Self, DomainError<DiagnosticReason>>) async throws(DomainError<DiagnosticReason>) -> Void,
    ) async throws(DomainError<DiagnosticReason>) {
        let level: [String] = Level.allCases.first { level in levels?.contains(level) ?? true }.map { level in ["--level", level.codes.streamed] } ?? []
        let format: String = try source.predicate(levels: levels, containing: text, codeSignature: codeSignature).predicateFormat
        let arguments: [String] = ["stream", "--style", "ndjson", "--predicate", format] + level
        let log = Configuration(executable: .path("/usr/bin/log"), arguments: Arguments(arguments))
        let decoder = JSONDecoder()
        do {
            let ran = try await Subprocess.run(log, input: .none, output: .sequence, error: .string(limit: 1 << 20)) { execution in
                defer { try? execution.send(signal: .terminate) }
                try await read(
                    execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).dropFirst()
                        .filter { line in !line.isEmpty }
                        .map { line throws -> Self in try decoder.decode(Self.self, from: Data(line.utf8)) }
                        .mapError { error in DomainError<DiagnosticReason>(subject: source.subject, error) }
                )
            }
            switch (ran.terminationStatus, ran.standardError) {
                case (.exited(0), _), (.signaled(SIGTERM), _): break
                case (let status, let standardError):
                    throw DomainError<DiagnosticReason>(
                        subject: source.subject,
                        reason: .process(DomainError<ProcessReason>(subject: source.subject, reason: .exit(status, standardError: standardError))),
                    )
            }
        } catch {
            throw DomainError<DiagnosticReason>(subject: source.subject, error)
        }
    }
}
