internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import OSLog
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct LogEntry: Encodable, Sendable {
    public enum Source: Sendable {
        case process(ProcessInstance)
        case executable(URL)
        case subsystem(String)
    }

    public enum Filter: Equatable, Sendable {
        case notable
        case matching(levels: Set<Level> = Set(Level.allCases), text: String? = nil)
    }

    public enum Update: Sendable {
        case entry(LogEntry)
        case dropped
    }

    public enum Level: String, CaseIterable, Encodable, Sendable {
        case debug
        case info
        case notice
        case error
        case fault

        fileprivate var codes: (level: OSLogEntryLog.Level, type: OSLogType, messageType: String) {
            switch self {
            case .debug: (.debug, .debug, "Debug")
            case .info: (.info, .info, "Info")
            case .notice: (.notice, .default, "Default")
            case .error: (.error, .error, "Error")
            case .fault: (.fault, .fault, "Fault")
            }
        }
    }

    public let date: Date
    public let level: Level?
    public let processIdentifier: pid_t
    public let process: String
    public let sender: String
    public let subsystem: String
    public let category: String
    public let composedMessage: String
}

extension LogEntry {
    private init(_ entry: OSLogEntryLog) {
        self.init(
            date: entry.date, level: Level.allCases.first { level in level.codes.level == entry.level }, processIdentifier: entry.processIdentifier, process: entry.process, sender: entry.sender,
            subsystem: entry.subsystem, category: entry.category, composedMessage: entry.composedMessage)
    }
}

extension LogEntry: Decodable {
    private enum Event: CodingKey {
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

    public init(from decoder: any Decoder) throws(any Error) {
        let event = try decoder.container(keyedBy: Event.self)
        let type = try event.decodeIfPresent(String.self, forKey: .messageType)
        func name(_ key: Event) throws(any Error) -> String { try FilePath(event.decode(String.self, forKey: key)).lastComponent?.string ?? "" }
        try self.init(
            date: Date(event.decode(String.self, forKey: .timestamp), strategy: Self.timestamp), level: Level.allCases.first { level in level.codes.messageType == type },
            processIdentifier: event.decode(pid_t.self, forKey: .processID), process: name(.processImagePath), sender: name(.senderImagePath), subsystem: event.decode(String.self, forKey: .subsystem),
            category: event.decode(String.self, forKey: .category), composedMessage: event.decode(String.self, forKey: .eventMessage))
    }
}

extension LogEntry {
    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)

    // --- [HISTORY]

    @concurrent public static func history(
        of source: Source, since earliest: Date = .distantPast, limit: Int, matching filter: Filter = .notable, startingWith span: Duration = .seconds(600)
    ) async throws(ProcessError) -> [Self] {
        limit <= 0
            ? []
            : try await withTaskExecutorPreference(queue) { () throws(ProcessError) -> [Self] in
                try ProcessError.checkCancellation()
                let matching = try source.predicate(filter)
                try ProcessError.checkCancellation()
                let (store, floor) = try source.store(since: earliest)
                let now = Date.now
                let span = max(.seconds(1), span)
                try ProcessError.checkCancellation()
                let oldest: Date? =
                    switch source {
                    case .process: floor
                    case _ where now.timeIntervalSince(floor) <= span / .seconds(1): floor
                    default: try ProcessError.catching { try store.getEntries(at: store.position(date: floor)).first { _ in true }?.date }
                    }
                try ProcessError.checkCancellation()
                return try oldest.map { oldest throws(ProcessError) in
                    try newest(limit, since: max(floor, oldest), until: now, over: span) { start, end in
                        let inside = NSCompoundPredicate(andPredicateWithSubpredicates: [matching, Self.written(since: start)])
                        let entries = try store.getEntries(
                            at: store.position(date: start), matching: NSCompoundPredicate(orPredicateWithSubpredicates: [inside] + [end].compacted().map(written(since:))))
                        return entries.lazy.prefix { entry in !Task.isCancelled && (end.map { end in entry.date < end } ?? true) }.compactMap { entry in (entry as? OSLogEntryLog).map(Self.init(_:)) }
                    }
                } ?? []
            }
    }

    private static func written(since date: Date) -> NSPredicate { NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), date]) }

    static func newest<Page: Sequence<Self>>(
        _ limit: Int, since earliest: Date, until latest: Date, over span: Duration, _ read: (Date, Date?) throws(any Error) -> Page
    ) throws(ProcessError) -> [Self] {
        let width = max(1, span / .seconds(1))
        let windows = sequence(first: (start: max(earliest, latest.addingTimeInterval(-width)), end: Date?.none, width: width)) { window in
            let width = window.width * 2
            return window.start > earliest ? (max(earliest, window.start.addingTimeInterval(-width)), window.start, width) : nil
        }
        return try ProcessError.catching {
            var found: [Self] = []
            try windows.lazy.prefix { _ in found.count < limit }.forEach { window in
                try ProcessError.checkCancellation()
                let page = try read(window.start, window.end)
                found.append(contentsOf: page.lazy.prefix { _ in !Task.isCancelled }.suffix(limit - found.count).reversed())
                try ProcessError.checkCancellation()
            }
            return found
        }
    }

    // --- [STREAM]

    public static func follow(_ source: Source, matching filter: Filter = .notable, _ body: (Update) async throws(ProcessError) -> Void) async throws(ProcessError) {
        try ProcessError.checkCancellation()
        let instance = source.instance
        _ = try ProcessError.catching { try instance?.requireLive() }
        let predicate = try source.predicate(filter).predicateFormat
        let log = Configuration(executable: .path("/usr/bin/log"), arguments: ["stream", "--style", "ndjson", "--level", filter.streamedLevel, "--predicate", predicate])
        switch instance {
        case nil: try await log.lines { lines async throws(ProcessError) in try await consume(lines, from: source, body) }
        case let instance?:
            let records = AsyncThrowingChannel<String, any Error>()
            async let _ = stream(log, untilExitOf: instance, to: records)
            let result = await Result { () async throws(ProcessError) in try await consume(records, from: source, body) }
            records.finish()
            try result.get()
        }
    }

    static func consume<Records: AsyncSequence>(_ lines: Records, from source: Source, _ body: (Update) async throws(ProcessError) -> Void) async throws(ProcessError) where Records.Element == String {
        try await ProcessError.catching {
            let instance = source.instance
            var iterator = lines.makeAsyncIterator()
            while let line = try await iterator.next(isolation: #isolation) {
                try ProcessError.checkCancellation()
                switch try instance?.presence() {
                case .living?, nil:
                    switch (instance, try Update(streamed: line)) {
                    case (_, nil): continue
                    case (let instance?, .entry(let entry)?) where entry.processIdentifier != instance.pid || entry.date < instance.startDate: continue
                    case (_, let update?): try await body(update)
                    }
                case .gone?, .replaced?, .zombie?: return
                }
            }
            try ProcessError.checkCancellation()
        }
    }

    private static func stream(_ log: Configuration, untilExitOf instance: ProcessInstance, to records: AsyncThrowingChannel<String, any Error>) async {
        do throws(ProcessError) {
            try await Task.race(
                { () async throws(ProcessError) in
                    try await log.lines { lines async throws(ProcessError) in
                        try await lines.forEach { line async throws(ProcessError) in
                            try ProcessError.checkCancellation()
                            await records.send(line)
                        }
                    }
                }, against: { await Result(catching: instance.waitForExit).map { _ in () }.mapError(ProcessError.system) })
            records.finish()
        } catch where Task.isCancelled { records.finish() } catch { records.fail(error) }
    }
}

extension LogEntry.Update {
    private static let decoder = JSONDecoder()

    init?(streamed line: String) throws(any Error) {
        switch line.utf8.first {
        case UInt8(ascii: "{")?: self = .entry(try Self.decoder.decode(LogEntry.self, from: Data(line.utf8)))
        case UInt8(ascii: "=")?: self = .dropped
        case _: return nil
        }
    }
}

extension LogEntry.Filter {
    var streamedLevel: String {
        switch self {
        case .notable: LogEntry.Level.debug.rawValue
        case .matching(let levels, _): [LogEntry.Level.debug, .info].first(where: levels.contains)?.rawValue ?? "default"
        }
    }
}

extension LogEntry.Source {
    fileprivate var instance: ProcessInstance? {
        switch self {
        case .process(let instance): instance
        case .executable, .subsystem: nil
        }
    }

    fileprivate func predicate(_ filter: LogEntry.Filter) throws(ProcessError) -> NSPredicate {
        let executable: URL? =
            switch (self, filter) {
            case (.process, .matching): nil
            default: try self.executable
            }
        let subsystem = { (identifier: String) in
            NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), identifier + ".")
        }
        let own: NSPredicate =
            switch self {
            case .process(let instance): NSPredicate(format: "%K == %d", #keyPath(OSLogEntryLog.processIdentifier), instance.pid)
            case .executable(let url): NSPredicate(format: "processImagePath == %@", (executable ?? url).path(percentEncoded: false))
            case .subsystem(let identifier): subsystem(identifier)
            }
        let wanted: [NSPredicate] =
            switch filter {
            case .notable:
                [NSCompoundPredicate(orPredicateWithSubpredicates: [Self.levels([.error, .fault])] + (executable.map { executable in Self.code(around: executable, subsystem: subsystem) } ?? []))]
            case .matching(let levels, let text):
                (levels == Set(LogEntry.Level.allCases) ? [] : [Self.levels(levels)])
                    + [text].compacted().map { text in NSPredicate(format: "%K CONTAINS[c] %@", #keyPath(OSLogEntry.composedMessage), text) }
            }
        return NSCompoundPredicate(andPredicateWithSubpredicates: [NSPredicate(format: "type == logEvent"), own] + wanted)
    }

    private var executable: URL? {
        get throws(ProcessError) {
            switch self {
            case .process(let instance): do { return try instance.executable().url } catch .noSuchFileOrDirectory { return nil } catch { throw .system(error) }
            case .executable(let url): return try ProcessError.catching { try FileError.ifPresent(url, url.canonical) }
            case .subsystem: return nil
            }
        }
    }

    private static func levels(_ levels: Set<LogEntry.Level>) -> NSPredicate {
        NSCompoundPredicate(
            orPredicateWithSubpredicates: LogEntry.Level.allCases.filter(levels.contains).map { level in NSPredicate(format: "logType == %@", NSNumber(value: level.codes.type.rawValue)) })
    }

    private static func code(around executable: URL, subsystem: (String) -> NSPredicate) -> [NSPredicate] {
        let folders = sequence(first: executable) { url in url.pathComponents.count > 1 ? url.deletingLastPathComponent() : nil }
        let resolved = executable.resolvingSymlinksInPath()
        let bundle = folders.lazy.compactMap(Bundle.init(url:)).first { bundle in bundle.executableURL?.resolvingSymlinksInPath() == resolved }
        let root = (bundle?.bundleURL ?? executable).path(percentEncoded: false)
        let sender = NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root, root.hasSuffix("/") ? root : root + "/")
        return [sender] + [bundle?.bundleIdentifier].compacted().map(subsystem)
    }

    fileprivate func store(since earliest: Date) throws(ProcessError) -> (store: OSLogStore, floor: Date) {
        switch self {
        case .process(let instance):
            let store = try instance.read(mapping: ProcessError.system) { () throws(ProcessError) in
                try ProcessError.catching { try instance.pid == getpid() ? OSLogStore(scope: .currentProcessIdentifier) : OSLogStore.local() }
            }
            return (store, max(earliest, instance.startDate))
        case .executable, .subsystem: return (try ProcessError.catching { try OSLogStore.local() }, earliest)
        }
    }
}
