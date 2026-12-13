internal import Algorithms
package import Applications
internal import AsyncAlgorithms
internal import Dispatch
internal import Encoding
internal import Files
package import Foundation
internal import OSLog
package import Processes
internal import Subprocess
package import System
internal import os

// --- [MODELS] --------------------------------------------------------------------------

package struct LogEntry: Encodable, Sendable {
    package struct QueryConfiguration: Equatable, Sendable {
        package static let defaultWindowSpan: Duration = .seconds(600)
        package static let defaultLevels: [Level] = [.error, .fault]
        package static let defaultLogExecutablePath = FilePath("/usr/bin/log")

        package var windowSpan: Duration
        package var defaultLevels: [Level]
        package var logExecutablePath: FilePath
        package var errorByteLimit: Int

        package init(
            windowSpan: Duration = Self.defaultWindowSpan,
            defaultLevels: [Level] = Self.defaultLevels,
            logExecutablePath: FilePath = Self.defaultLogExecutablePath,
            errorByteLimit: Int = Configuration.outputByteLimit
        ) {
            self.windowSpan = max(.seconds(1), windowSpan)
            self.defaultLevels = defaultLevels
            self.logExecutablePath = logExecutablePath
            self.errorByteLimit = max(0, errorByteLimit)
        }
    }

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

        private static let levels: [OSLogEntryLog.Level: Self] = allCases.keyed(by: \.codes.level)
        private static let messageTypes: [String: Self] = allCases.keyed(by: \.codes.messageType)

        fileprivate init?(_ level: OSLogEntryLog.Level) {
            switch Self.levels[level] {
            case let known?: self = known
            case nil: return nil
            }
        }

        fileprivate init?(messageType: String) {
            switch Self.messageTypes[messageType] {
            case let known?: self = known
            case nil: return nil
            }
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
            date: entry.date, level: Level(entry.level), processIdentifier: entry.processIdentifier, process: entry.process, sender: entry.sender, subsystem: entry.subsystem, category: entry.category,
            composedMessage: entry.composedMessage)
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

    package init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let event = try decoder.container(keyedBy: Event.self)
            return try Self(
                date: Date(event.decode(String.self, forKey: .timestamp), strategy: Self.timestamp), level: event.decodeIfPresent(String.self, forKey: .messageType).flatMap(Level.init(messageType:)),
                processIdentifier: event.decode(pid_t.self, forKey: .processID), process: FilePath(event.decode(String.self, forKey: .processImagePath)).lastComponent?.string ?? "",
                sender: FilePath(event.decode(String.self, forKey: .senderImagePath)).lastComponent?.string ?? "", subsystem: event.decode(String.self, forKey: .subsystem),
                category: event.decode(String.self, forKey: .category), composedMessage: event.decode(String.self, forKey: .eventMessage))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogEntry.Source {
    fileprivate func predicate(
        levels: [LogEntry.Level]?, containing text: String?, defaultLevels: [LogEntry.Level], codeSignature: (@Sendable (FilePath) throws(HostingError) -> CodeSignature?)?
    ) throws(HostingError) -> NSPredicate {
        let resolved = Result { () throws(Errno) -> FilePath in
            switch self {
            case .process(let instance): try instance.executable()
            case .executable(let url): try url.canonical().filePath
            }
        }
        let image: FilePath? =
            switch resolved {
            case .success(let path): path
            case .failure(.noSuchProcess), .failure(.noSuchFileOrDirectory): nil
            case .failure(let code): throw HostingError(.system(code))
            }
        let own: NSPredicate =
            switch self {
            case .process(let instance): NSPredicate(format: "%K == %d", #keyPath(OSLogEntryLog.processIdentifier), instance.pid)
            case .executable(let url): NSPredicate(format: "processImagePath == %@", image?.string ?? url.path(percentEncoded: false))
            }
        let scope: [NSPredicate] = [NSPredicate(format: "type == logEvent"), own]
        let levelPredicate = NSCompoundPredicate(
            orPredicateWithSubpredicates: (levels ?? defaultLevels).map { level in NSPredicate(format: "logType == %@", NSNumber(value: level.codes.logType.rawValue)) })
        let matching: [NSPredicate] =
            switch (levels, text) {
            case (nil, nil): try Self.defaultPredicates(image: image, levelPredicate: levelPredicate, codeSignature: codeSignature)
            case (_, _): [levels.map { _ in levelPredicate }, text.map { text in NSPredicate(format: "%K CONTAINS[c] %@", #keyPath(OSLogEntry.composedMessage), text) }].compactMap(\.self)
            }
        return NSCompoundPredicate(andPredicateWithSubpredicates: scope + matching)
    }

    private static func defaultPredicates(
        image: FilePath?, levelPredicate: NSPredicate, codeSignature: (@Sendable (FilePath) throws(HostingError) -> CodeSignature?)?
    ) throws(HostingError) -> [NSPredicate] {
        let signature = try image.map { path throws(HostingError) in
            switch codeSignature {
            case let lookup?: try lookup(path)
            case nil: try HostingError.catching { try CodeSignature.of(path) }
            }
        }.flatMap(\.self)
        let sender = signature.map { signed in
            let root = signed.location.path(percentEncoded: false)
            return NSPredicate(format: "senderImagePath == %@ OR senderImagePath BEGINSWITH %@", root, root + "/")
        }
        let subsystem = signature?.bundleIdentifier.map { identifier in
            NSPredicate(format: "%K == %@ OR %K BEGINSWITH %@", #keyPath(OSLogEntryLog.subsystem), identifier, #keyPath(OSLogEntryLog.subsystem), identifier + ".")
        }
        return [NSCompoundPredicate(orPredicateWithSubpredicates: [levelPredicate] + [sender, subsystem].compactMap(\.self))]
    }
}

extension LogEntry {
    // --- [HISTORY]

    private static let queue = DispatchQueue(label: String(reflecting: Self.self), attributes: .concurrent)

    @concurrent package static func history(
        of source: Source, since: Date, limit: Int, levels: [Level]? = nil, containing text: String? = nil, configuration: QueryConfiguration = .init(),
        codeSignature: (@Sendable (FilePath) throws(HostingError) -> CodeSignature?)? = nil
    ) async throws(HostingError) -> [Self] {
        try await withTaskExecutorPreference(queue) { () throws(HostingError) -> [Self] in
            let matching = try source.predicate(levels: levels, containing: text, defaultLevels: configuration.defaultLevels, codeSignature: codeSignature)
            return try HostingError.catching {
                let current = try ProcessInstance.current()
                let (store, floor): (OSLogStore, Date) =
                    switch source {
                    case .process(let instance) where instance == current: (try OSLogStore(scope: .currentProcessIdentifier), since)
                    case .process(let instance): (try OSLogStore.local(), max(since, Date(timeIntervalSince1970: TimeInterval(instance.started) / TimeInterval(USEC_PER_SEC))))
                    case .executable: (try OSLogStore.local(), since)
                    }
                let first = try store.getEntries(at: store.position(date: floor)).first(where: { _ in true })?.date
                return switch first {
                case nil: []
                case let first?: try Self.history(in: store, matching: matching, earliest: max(floor, first), limit: limit, endingAt: .now, windowSpan: configuration.windowSpan)
                }
            }
        }
    }

    private static func history(in store: OSLogStore, matching: NSPredicate, earliest: Date, limit: Int, endingAt now: Date, windowSpan: Duration) throws(HostingError) -> [Self] {
        let span = windowSpan / .seconds(1)
        let newest = max(earliest, now.addingTimeInterval(-span))
        let windows = sequence(state: (start: newest, end: Date?.none, remaining: limit)) { window -> Result<[Self], any Error>? in
            switch window.remaining {
            case ...0: return nil
            default:
                let (start, end, room) = window
                let read = Result { () throws -> [Self] in
                    try Task.checkCancellation()
                    let inside = NSCompoundPredicate(andPredicateWithSubpredicates: [matching, NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), start])])
                    let later = end.map { NSPredicate(format: "%K >= %@", argumentArray: [#keyPath(OSLogEntry.date), $0]) }
                    let query = NSCompoundPredicate(orPredicateWithSubpredicates: [inside] + [later].compactMap(\.self))
                    let entries = try store.getEntries(at: store.position(date: start), matching: query)
                    let batch: [Self] = entries.lazy.prefix { entry in end.map { end in entry.date < end } ?? true }.compactMap { entry in (entry as? OSLogEntryLog).map(Self.init(_:)) }
                    return Array(batch.suffix(room).reversed())
                }
                let received: Int =
                    switch read {
                    case .success(let entries): entries.count
                    case .failure: 0
                    }
                window = (max(earliest, start.addingTimeInterval(-span)), start, start > earliest ? room - received : 0)
                return read
            }
        }
        return try HostingError.catching { try windows.flatMap { try $0.get() } }
    }

    // --- [STREAM]

    package static func stream(
        of source: Source, levels: [Level]? = nil, containing text: String? = nil, configuration: QueryConfiguration = .init(),
        codeSignature: (@Sendable (FilePath) throws(HostingError) -> CodeSignature?)? = nil, _ read: (any AsyncSequence<Self, HostingError>) async throws(HostingError) -> Void
    ) async throws(HostingError) {
        let level: [String] = Level.allCases.first { level in levels?.contains(level) ?? true }.map { level in ["--level", level.codes.streamed] } ?? []
        let format: String = try source.predicate(levels: levels, containing: text, defaultLevels: configuration.defaultLevels, codeSignature: codeSignature).predicateFormat
        let arguments: [String] = ["stream", "--style", "ndjson", "--predicate", format] + level
        let log = Configuration(executable: .path(configuration.logExecutablePath), arguments: Arguments(arguments))
        let decoder = JSONDecoder()
        let streamed = try await HostingError.catching(as: HostingError.Reason.process) { () async throws(ProcessError) in
            try await log.run(
                input: .none, output: .sequence, error: .string(limit: configuration.errorByteLimit), accepting: { status in status.isSuccess || status == .signaled(SIGTERM) },
                body: { execution async in
                    defer { _ = Result { try execution.send(signal: .terminate) } }
                    return await Result { () async throws(HostingError) in
                        try await read(
                            execution.standardOutput.strings(separatedBy: .unicodeScalarSequence(["\n"])).dropFirst().filter { line in !line.isEmpty }.map { line throws -> Self in
                                try decoder.decode(Self.self, from: Data(line.utf8))
                            }.mapError { error in HostingError(HostingError.reason(classifying: error)) })
                    }
                })
        }
        try streamed.closureResult.get()
    }
}
