internal import Algorithms
internal import AsyncAlgorithms
public import CasePaths
internal import Concurrency
public import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
internal import OSLog
public import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LogEntry: Encodable, Sendable {
    @CasePathable public enum Source: Sendable {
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
        case debug, info, notice, error, fault

        fileprivate var codes: (level: OSLogEntryLog.Level, type: OSLogType, messageType: String) {
            switch self {
            case .debug: (.debug, .debug, rawValue)
            case .info: (.info, .info, rawValue)
            case .notice: (.notice, .default, "default")
            case .error: (.error, .error, rawValue)
            case .fault: (.fault, .fault, rawValue)
            }
        }

        fileprivate static let levels = Dictionary(uniqueKeysWithValues: allCases.map { ($0.codes.level, $0) })
        fileprivate static let messages = Dictionary(uniqueKeysWithValues: allCases.map { ($0.codes.messageType, $0) })
    }

    private enum CodingKeys: CodingKey { case date, level, processIdentifier, process, sender, subsystem, category, composedMessage }

    public let date: Date
    public let level: Level?
    public let processIdentifier: pid_t
    public let process: String
    public let sender: String
    public let subsystem: String
    public let category: String
    public let composedMessage: String
    @Init(default: nil) public let threadIdentifier: UInt64?
    @Init(default: nil) public let activityIdentifier: UInt64?
    @Init(default: nil) public let formatString: String?
}

extension LogEntry {
    private init(_ entry: OSLogEntryLog) {
        self.init(
            date: entry.date, level: Level.levels[entry.level], processIdentifier: entry.processIdentifier, process: entry.process, sender: entry.sender, subsystem: entry.subsystem,
            category: entry.category, composedMessage: entry.composedMessage, threadIdentifier: entry.threadIdentifier, activityIdentifier: entry.activityIdentifier, formatString: entry.formatString)
    }
}

extension LogEntry: Decodable {
    fileprivate enum Event: CodingKey {
        case eventType, timestamp, messageType, processID, processImagePath, senderImagePath, subsystem, category, eventMessage, threadID, activityIdentifier, formatString, finished
    }

    private static let timestamp = Date.ISO8601FormatStyle(dateTimeSeparator: .space, includingFractionalSeconds: true)

    public init(from decoder: any Decoder) throws(any Error) { try self.init(decoder.container(keyedBy: Event.self)) }

    fileprivate init(_ event: KeyedDecodingContainer<Event>) throws(any Error) {
        let type = try event.decodeIfPresent(String.self, forKey: .messageType)?.lowercased()
        func name(_ key: Event) throws(any Error) -> String { try FilePath(event.decode(String.self, forKey: key)).lastComponent?.string ?? "" }
        try self.init(
            date: Date(event.decode(String.self, forKey: .timestamp), strategy: Self.timestamp), level: type.flatMap { Level.messages[$0] }, processIdentifier: event.decode(forKey: .processID),
            process: name(.processImagePath), sender: name(.senderImagePath), subsystem: event.decode(forKey: .subsystem), category: event.decode(forKey: .category),
            composedMessage: event.decode(forKey: .eventMessage), threadIdentifier: event.decodeIfPresent(UInt64.self, forKey: .threadID),
            activityIdentifier: event.decodeIfPresent(UInt64.self, forKey: .activityIdentifier), formatString: event.decodeIfPresent(String.self, forKey: .formatString))
    }
}

// --- [HISTORY] -------------------------------------------------------------------------

extension LogEntry {
    private static let queue = DispatchConcurrentQueue(label: String(reflecting: Self.self))

    @concurrent public static func history(
        of source: Source? = nil, in archive: URL? = nil, since earliest: Date = .distantPast, limit: Int, matching filter: Filter = .notable, startingWith span: Duration = .seconds(600)
    ) async throws(ProcessError) -> [Self] {
        try await withTaskExecutorPreference(queue) { () throws(ProcessError) -> [Self] in
            try ProcessError.checkCancellation()
            let instance = source?[case: \.process]
            let selection = try limit > 0 ? filter.predicate(from: source, in: archive) : nil
            switch selection {
            case nil: return []
            case let matching?:
                let store = try ProcessError.catching {
                    switch (archive, instance) {
                    case (let archive?, _): try OSLogStore(url: archive)
                    case (nil, nil): try OSLogStore.local()
                    case (nil, let process?):
                        try process.read(mapping: ProcessError.system) { () throws(ProcessError) in
                            try ProcessError.catching { try OSLogStore(scope: process.pid == getpid() ? .currentProcessIdentifier : .system) }
                        }
                    }
                }
                try ProcessError.checkCancellation()
                let latest = try ProcessError.catching { try archive == nil ? Date.now : store.getEntries(with: .reverse).first { _ in true }?.date ?? .now }
                let oldest: Date? =
                    switch instance {
                    case let instance? where instance.pid != getpid(): instance.startDate
                    case _ where latest.timeIntervalSince(earliest) <= span / .seconds(1): earliest
                    default: try ProcessError.catching { try store.getEntries(at: store.position(date: earliest)).first { _ in true }?.date }
                    }
                try ProcessError.checkCancellation()
                let entries: [Self] =
                    try oldest.map { oldest throws(ProcessError) in
                        try newest(limit, since: max(earliest, oldest), until: latest, over: span) { start, end in
                            let inside = NSCompoundPredicate(andPredicateWithSubpredicates: [matching, Self.written(since: start)])
                            let entries = try store.getEntries(
                                at: store.position(date: start), matching: NSCompoundPredicate(orPredicateWithSubpredicates: [inside] + [end].compacted().map(written(since:))))
                            return entries.lazy.prefix { entry in !Task.isCancelled && (end.map { end in entry.date < end } ?? true) }.compactMap { $0 as? OSLogEntryLog }
                        }.map { entry throws(ProcessError) in
                            try ProcessError.checkCancellation()
                            return autoreleasepool { Self(entry) }
                        }
                    } ?? []
                let local = archive == nil ? instance : nil
                try ProcessError.catching { try Errno.require(local?.presence() != .replaced, .noSuchProcess) }
                return entries
            }
        }
    }

    static func newest<Page: Sequence>(
        _ limit: Int, since earliest: Date, until latest: Date, over span: Duration, _ read: (Date, Date?) throws(any Error) -> Page
    ) throws(ProcessError) -> [Page.Element] {
        let width = max(1, span / .seconds(1))
        let windows = sequence(first: (start: max(earliest, latest.addingTimeInterval(-width)), end: Date?.none, width: width)) { window in
            let width = window.width * 2
            return window.start > earliest ? (max(earliest, window.start.addingTimeInterval(-width)), window.start, width) : nil
        }
        return try ProcessError.catching {
            var remaining = max(0, limit)
            let found = try windows.lazy.prefix { _ in remaining > 0 }.flatMap { window throws(any Error) -> ReversedCollection<[Page.Element]> in
                try ProcessError.checkCancellation()
                let page = try read(window.start, window.end)
                let tail = sequence(state: page.makeIterator()) { iterator in Task.isCancelled ? nil : autoreleasepool { iterator.next() } }.suffix(remaining)
                remaining -= tail.count
                return tail.reversed()
            }
            try ProcessError.checkCancellation()
            return found
        }
    }

    private static func written(since date: Date) -> NSPredicate { NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), date]) }
}

// --- [STREAM] --------------------------------------------------------------------------

extension LogEntry {
    public static func follow(
        _ source: Source, matching filter: Filter = .notable, using tool: Executable = .name("log"), _ body: (Update) async throws(ProcessError) -> Void
    ) async throws(ProcessError) {
        try ProcessError.checkCancellation()
        let instance = source[case: \.process]
        _ = try ProcessError.catching { try instance?.requireRunning() }
        let invocation = try filter.predicate(from: source, includingLosses: true).map { selection in
            Configuration(
                executable: tool, arguments: ["stream", "--style", "ndjson", "--no-backtrace", "--level", filter.streamedLevel, "--predicate", selection.predicateFormat],
                platformOptions: .session(shutDownWithin: .zero))
        }
        switch (invocation, instance) {
        case (nil, _): return
        case (let log?, nil): try await log.lines { lines async throws(ProcessError) in try await consume(lines, from: source, body) }
        case (let log?, let instance?):
            let records = AsyncChannel<Result<String, ProcessError>>()
            async let _ = stream(log, untilExitOf: instance, to: records)
            defer { records.finish() }
            try await consume(records.map { try $0.get() }, from: source, body)
        }
    }

    static func consume<Records: AsyncSequence>(_ lines: Records, from source: Source, _ body: (Update) async throws(ProcessError) -> Void) async throws(ProcessError) where Records.Element == String {
        try await ProcessError.catching {
            let instance = source[case: \.process]
            var iterator = lines.makeAsyncIterator()
            while !Task.isCancelled, let line = try await iterator.next(isolation: #isolation), try (instance?.presence() ?? .running) == .running {
                try ProcessError.checkCancellation()
                switch (instance, try Update(streamed: line)) {
                case (_, nil): continue
                case (let instance?, .entry(let entry)?) where entry.processIdentifier != instance.pid || entry.date < instance.startDate: continue
                case (_, let update?): try await body(update)
                }
            }
            try ProcessError.checkCancellation()
        }
    }

    private static func stream(_ log: Configuration, untilExitOf instance: ProcessInstance, to records: AsyncChannel<Result<String, ProcessError>>) async {
        defer { records.finish() }
        @Sendable func forward(_ lines: some AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) {
            var iterator = lines.makeAsyncIterator()
            while !Task.isCancelled, let line = try await iterator.next(isolation: #isolation) { await records.send(.success(line)) }
        }
        do throws(ProcessError) {
            try await Task.race(
                { () async throws(ProcessError) in try await log.lines { lines async throws(ProcessError) in try await forward(lines) } },
                against: { await Result(catching: instance.waitForExit).map { _ in () }.mapError(ProcessError.system) })
        } catch { await records.send(.failure(error)) }
    }
}

extension LogEntry.Filter {
    fileprivate func predicate(from source: LogEntry.Source?, in archive: URL? = nil, includingLosses: Bool = false) throws(ProcessError) -> NSPredicate? {
        let own: NSPredicate?
        let executable: FilePath?
        switch source {
        case nil: (own, executable) = (nil, nil)
        case .process(let instance)?:
            own = NSPredicate(format: "%K == %d", #keyPath(OSLogEntryLog.processIdentifier), instance.pid)
            executable = try ProcessError.catching { try self == .notable && archive == nil ? FileError.ifPresent(instance.executable) : nil }
        case .executable(let url)?:
            executable = try ProcessError.catching { try FileError.ifPresent(url) { try url.localPath.resolved() } }
            own = NSPredicate(format: "processImagePath == %@", executable?.string ?? url.path(percentEncoded: false))
        case .subsystem(let identifier)?:
            executable = nil
            own = Self.subsystem(named: identifier)
        }
        let wanted: [NSPredicate]
        switch self {
        case .notable: wanted = [NSCompoundPredicate(orPredicateWithSubpredicates: [Self.levels([.error, .fault])] + (executable.map(Self.code(around:)) ?? []))]
        case .matching(let levels, _) where levels.isEmpty: return nil
        case .matching(let levels, let text):
            wanted =
                (levels.count == LogEntry.Level.allCases.count ? [] : [Self.levels(levels)])
                + [text].compacted().map { text in NSPredicate(format: "%K CONTAINS[c] %@", #keyPath(OSLogEntry.composedMessage), text) }
        }
        let logs = NSCompoundPredicate(andPredicateWithSubpredicates: [LogEntry.Update.Kind.logEvent.predicate] + wanted)
        let events = includingLosses ? NSCompoundPredicate(orPredicateWithSubpredicates: [logs, LogEntry.Update.Kind.lossEvent.predicate]) : logs
        return own.map { NSCompoundPredicate(andPredicateWithSubpredicates: [$0, events]) } ?? events
    }

    private static func levels(_ levels: Set<LogEntry.Level>) -> NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: LogEntry.Level.allCases.filter(levels.contains).map { level in NSPredicate(format: "logType == %d", Int32(level.codes.type.rawValue)) })
    }

    private static func subsystem(named identifier: String) -> NSPredicate {
        NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), identifier + ".")
    }

    private static func code(around executable: FilePath) -> [NSPredicate] {
        let resolved = executable.url.resolvingSymlinksInPath()
        let bundle = executable.ancestors.dropFirst().lazy.compactMap { Bundle(url: $0.url(isDirectory: true)) }.first { $0.executableURL?.resolvingSymlinksInPath() == resolved }
        let root = bundle?.bundleURL.path(percentEncoded: false) ?? executable.string
        let sender = NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root, root.hasSuffix("/") ? root : root + "/")
        return [sender] + [bundle?.bundleIdentifier].compacted().map(subsystem(named:))
    }

    var streamedLevel: String {
        switch self {
        case .notable: LogEntry.Level.debug.rawValue
        case .matching(let levels, _): ([LogEntry.Level.debug, .info].first(where: levels.contains) ?? .notice).codes.messageType
        }
    }
}

extension LogEntry.Update {
    fileprivate enum Kind: String, Decodable {
        case logEvent, lossEvent

        var predicate: NSPredicate { NSPredicate(format: "type == %K", rawValue) }
    }

    private static let decoder = JSONDecoder()

    init?(streamed line: String) throws(any Error) {
        switch line.first(where: { !$0.isWhitespace }) {
        case "{"?:
            let update = try Self.decoder.decode(from: Data(line.utf8)) { decoder -> Self? in
                let event = try decoder.container(keyedBy: LogEntry.Event.self)
                return switch try event.decodeIfPresent(Kind.self, forKey: .eventType) {
                case .lossEvent?: .dropped
                case nil where event.contains(.finished): nil
                case nil, .logEvent?: try .entry(LogEntry(event))
                }
            }
            switch update {
            case let value?: self = value
            case nil: return nil
            }
        case "="?: self = .dropped
        default: return nil
        }
    }
}
