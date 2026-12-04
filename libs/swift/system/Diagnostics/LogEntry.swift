import AsyncAlgorithms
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

        init?(_ level: OSLogEntryLog.Level) {
            guard let known = Self.levels[level] else { return nil }
            self = known
        }

        init?(messageType: String) {
            guard let known = Self.messageTypes[messageType] else { return nil }
            self = known
        }

        var codes: (level: OSLogEntryLog.Level, logType: OSLogType, messageType: String, streamed: String) {
            switch self {
                case .debug: (.debug, .debug, "Debug", "debug")
                case .info: (.info, .info, "Info", "info")
                case .notice: (.notice, .default, "Default", "default")
                case .error: (.error, .error, "Error", "default")
                case .fault: (.fault, .fault, "Fault", "default")
            }
        }
    }

    let date: Date
    let level: Level?
    let processIdentifier: pid_t
    let process: String
    let sender: String
    let subsystem: String
    let category: String
    let composedMessage: String
}

extension LogEntry {
    init(_ entry: OSLogEntryLog) {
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
            case .process(let instance): instance.rawValue
            case .executable(let url): url.path(percentEncoded: false)
        }
    }

    private var image: FilePath? {
        get throws(ProcessFailure) {
            do throws(Errno) {
                return switch self {
                    case .process(let instance): try instance.executable()
                    case .executable(let url): try url.ifPresent { () throws(Errno) -> FilePath in try FilePath(url.canonical().path(percentEncoded: false)) }
                }
            } catch where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) {
                return nil
            } catch {
                throw ProcessFailure(subject: subject, reason: .system(error))
            }
        }
    }

    fileprivate func predicate(levels: [LogEntry.Level]?, containing text: String?) throws(ProcessFailure) -> NSPredicate {
        let image: FilePath? = try image
        let own: NSPredicate =
            switch self {
                case .process(let instance): NSPredicate(format: "%K == %d", #keyPath(OSLogEntryLog.processIdentifier), instance.pid)
                case .executable(let url): NSPredicate(format: "processImagePath == %@", image?.string ?? url.path(percentEncoded: false))
            }
        let scope: [NSPredicate] = [NSPredicate(format: "type == logEvent"), own]
        let types = NSCompoundPredicate(
            orPredicateWithSubpredicates: (levels ?? [.error, .fault]).map { (level: LogEntry.Level) -> NSPredicate in
                NSPredicate(format: "logType == %@", NSNumber(value: level.codes.logType.rawValue))
            }
        )
        let asked: [NSPredicate?] = [
            levels.map { _ in types }, text.map { (text: String) -> NSPredicate in NSPredicate(format: "%K CONTAINS[c] %@", #keyPath(OSLogEntry.composedMessage), text) },
        ]
        guard levels == nil, text == nil else { return NSCompoundPredicate(andPredicateWithSubpredicates: scope + asked.compactMap(\.self)) }
        var (code, location): (SecStaticCode?, CFURL?) = (nil, nil)
        let created: OSStatus = image.map { (image: FilePath) -> OSStatus in unsafe SecStaticCodeCreateWithPath(URL(filePath: image.string) as CFURL, [], &code) } ?? errSecCSStaticCodeNotFound
        let status: OSStatus = code.map { (code: SecStaticCode) -> OSStatus in unsafe SecCodeCopyPath(code, [], &location) } ?? created
        let root: FilePath? =
            switch (status, location) {
                case (errSecSuccess, let location?): FilePath((location as URL).path(percentEncoded: false))
                case (errSecCSStaticCodeNotFound, _): nil
                case (let status, _): throw ProcessFailure(subject: subject, reason: .security(ProcessFailure.Status(security: status), nil))
            }
        let sender: [NSPredicate] =
            root.map { (root: FilePath) -> [NSPredicate] in [NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root.string, root.string + "/")] } ?? []
        let subsystem: [NSPredicate] =
            root.flatMap { (root: FilePath) -> String? in Bundle(path: root.string)?.bundleIdentifier }
            .map { (identifier: String) -> [NSPredicate] in
                [NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), identifier + ".")]
            } ?? []
        return NSCompoundPredicate(andPredicateWithSubpredicates: scope + [NSCompoundPredicate(orPredicateWithSubpredicates: [types] + sender + subsystem)])
    }
}

extension LogEntry {
    // --- [HISTORY]

    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)
    private static let span: TimeInterval = 600

    @concurrent
    package static func history(of source: Source, since: Date, limit: Int, levels: [Level]? = nil, containing text: String? = nil) async throws(ProcessFailure) -> [Self] {
        try await withTaskExecutorPreference(queue) { () throws(ProcessFailure) -> [Self] in
            let matching: NSPredicate = try source.predicate(levels: levels, containing: text)
            let current: ProcessInstance = try ProcessInstance.current()
            do {
                let store: OSLogStore =
                    switch source {
                        case .process(let instance) where instance == current: try OSLogStore(scope: .currentProcessIdentifier)
                        case .process, .executable: try OSLogStore.local()
                    }
                let earliest: Date =
                    switch source {
                        case .process(let instance): max(since, Date(timeIntervalSince1970: TimeInterval(instance.started) / TimeInterval(USEC_PER_SEC)))
                        case .executable: try max(since, store.getEntries(at: store.position(date: since)).first { _ in true }?.date ?? .now)
                    }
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
                        .prefix { (entry: OSLogEntry) -> Bool in entry.date < end }
                        .compactMap { (entry: OSLogEntry) -> Self? in (entry as? OSLogEntryLog).map(Self.init(_:)) }
                        .suffix(limit - found.count)
                        .reversed()
                    end = start
                }
                return found
            } catch {
                throw ProcessFailure(subject: source.subject, error)
            }
        }
    }

    // --- [STREAM]

    package static func stream(
        of source: Source,
        levels: [Level]? = nil,
        containing text: String? = nil,
        _ read: (any AsyncSequence<Self, ProcessFailure>) async throws(ProcessFailure) -> Void,
    ) async throws(ProcessFailure) {
        let level: [String] = Level.allCases.first { (level: Level) -> Bool in levels?.contains(level) ?? true }.map { (level: Level) -> [String] in ["--level", level.codes.streamed] } ?? []
        let format: String = try source.predicate(levels: levels, containing: text).predicateFormat
        let arguments: [String] = ["stream", "--style", "ndjson", "--predicate", format] + level
        let log = Configuration(executable: .path("/usr/bin/log"), arguments: Arguments(arguments))
        let decoder = JSONDecoder()
        let ran: (status: TerminationStatus, standardError: String)
        do {
            let result = try await Subprocess.run(log, input: .none, output: .sequence, error: .string(limit: 1 << 20)) { execution in
                try await read(
                    execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).dropFirst()
                        .map { (line: String) throws -> Self in try decoder.decode(Self.self, from: Data(line.utf8)) }
                        .mapError { (error: any Error) -> ProcessFailure in ProcessFailure(subject: source.subject, error) }
                )
                try execution.send(signal: .terminate)
            }
            ran = (result.terminationStatus, result.standardError)
        } catch {
            throw ProcessFailure(subject: source.subject, error)
        }
        switch ran.status {
            case .exited(0), .signaled(SIGTERM): break
            case let status: throw ProcessFailure(subject: source.subject, reason: .exit(status, standardError: ran.standardError))
        }
    }
}
