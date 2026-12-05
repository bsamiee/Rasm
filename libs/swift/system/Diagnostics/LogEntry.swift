import AsyncAlgorithms
import CodeSigning
import Files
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

    fileprivate func predicate(levels: [LogEntry.Level]?, containing text: String?) throws(DiagnosticFailure) -> NSPredicate {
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
            throw DiagnosticFailure(subject: subject, reason: .system(error))
        }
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
        let signature: CodeSignature?
        do throws(CodeSigningFailure) {
            signature = try image.flatMap { image throws(CodeSigningFailure) -> CodeSignature? in try CodeSignature(at: image) }
        } catch  where error.reason == .security(CodeSigningFailure.Status(errSecCSStaticCodeNotFound), nil) {
            signature = nil
        } catch {
            throw DiagnosticFailure(subject: subject, reason: .codeSigning(error))
        }
        let root: FilePath? = signature.map(\.location.filePath)
        let sender: [NSPredicate] =
            root.map { root in [NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root.string, root.string + "/")] } ?? []
        let subsystem: [NSPredicate]
        if let identifier = signature?.bundleIdentifier {
            let prefix = identifier + "."
            subsystem = [NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), prefix)]
        } else {
            subsystem = []
        }
        return NSCompoundPredicate(andPredicateWithSubpredicates: scope + [NSCompoundPredicate(orPredicateWithSubpredicates: [types] + sender + subsystem)])
    }
}

extension LogEntry {
    // --- [HISTORY]

    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)
    private static let span: TimeInterval = 600

    @concurrent
    package static func history(of source: Source, since: Date, limit: Int, levels: [Level]? = nil, containing text: String? = nil) async throws(DiagnosticFailure) -> [Self] {
        try await withTaskExecutorPreference(queue) { () throws(DiagnosticFailure) -> [Self] in
            let matching: NSPredicate = try source.predicate(levels: levels, containing: text)
            let current: ProcessInstance
            do throws(ProcessFailure) { current = try ProcessInstance.current() } catch { throw DiagnosticFailure(subject: source.subject, reason: .process(error)) }
            do {
                let store: OSLogStore =
                    switch source {
                        case .process(let instance) where instance == current: try OSLogStore(scope: .currentProcessIdentifier)
                        case .process, .executable: try OSLogStore.local()
                    }
                let floor: Date =
                    switch source {
                        case .process(let instance): max(since, Date(timeIntervalSince1970: TimeInterval(instance.started) / TimeInterval(USEC_PER_SEC)))
                        case .executable: since
                    }
                let earliest: Date = try max(floor, store.getEntries(at: store.position(date: floor)).first { _ in true }?.date ?? .now)
                var found: [Self] = []
                var end: Date = .now
                while found.count < limit, end > earliest {
                    try Task.checkCancellation()
                    let start: Date = max(earliest, end.addingTimeInterval(-Self.span))
                    let inside = NSCompoundPredicate(andPredicateWithSubpredicates: [matching, NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), start])])
                    let entries = try store.getEntries(
                        at: store.position(date: start),
                        matching: NSCompoundPredicate(orPredicateWithSubpredicates: [inside, NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), end])]),
                    )
                    found += entries.lazy
                        .prefix { entry in entry.date < end }
                        .compactMap { entry in (entry as? OSLogEntryLog).map(Self.init(_:)) }
                        .suffix(limit - found.count)
                        .reversed()
                    end = start
                }
                return found
            } catch {
                throw DiagnosticFailure(subject: source.subject, error)
            }
        }
    }

    // --- [STREAM]

    package static func stream(
        of source: Source,
        levels: [Level]? = nil,
        containing text: String? = nil,
        _ read: (any AsyncSequence<Self, DiagnosticFailure>) async throws(DiagnosticFailure) -> Void,
    ) async throws(DiagnosticFailure) {
        let level: [String] = Level.allCases.first { level in levels?.contains(level) ?? true }.map { level in ["--level", level.codes.streamed] } ?? []
        let format: String = try source.predicate(levels: levels, containing: text).predicateFormat
        let arguments: [String] = ["stream", "--style", "ndjson", "--predicate", format] + level
        let log = Configuration(executable: .path("/usr/bin/log"), arguments: Arguments(arguments))
        let decoder = JSONDecoder()
        let ran: (status: TerminationStatus, standardError: String)
        do {
            let result = try await Subprocess.run(log, input: .none, output: .sequence, error: .string(limit: 1 << 20)) { execution in
                do {
                    try await read(
                        execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).dropFirst()
                            .filter { line in !line.isEmpty }
                            .map { line throws -> Self in try decoder.decode(Self.self, from: Data(line.utf8)) }
                            .mapError { error in DiagnosticFailure(subject: source.subject, error) }
                    )
                } catch {
                    try? execution.send(signal: .terminate)
                    throw error
                }
                try execution.send(signal: .terminate)
            }
            ran = (result.terminationStatus, result.standardError)
        } catch {
            throw DiagnosticFailure(subject: source.subject, error)
        }
        switch ran.status {
            case .exited(0), .signaled(SIGTERM): break
            case let status: throw DiagnosticFailure(subject: source.subject, reason: .exit(status, standardError: ran.standardError))
        }
    }
}
