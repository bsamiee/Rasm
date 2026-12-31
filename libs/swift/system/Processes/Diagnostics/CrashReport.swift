internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Darwin
internal import Encoding
public import Files
public import Foundation
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct CrashReport: Encodable, Hashable, Sendable {
    public enum Kind: String, Encodable, Sendable {
        case crash
        case hang
        case diag
        case spin
    }

    public struct Exception: Codable, Hashable, Sendable {
        public let type: String
        public let signal: String?
        public let subtype: String?
        public let message: String?
        public let rawCodes: [Int64]?
    }

    public struct Termination: Codable, Hashable, Sendable {
        public let namespace: String
        public let code: UInt64?
        public let indicator: String?
        public let byProc: String?
        public let reasons: [String]?
        public let details: [String]?
    }

    private enum CodingKeys: CodingKey {
        case url, kind, date, pid, launched, name, executable, coalition, bundleIdentifier, event, exception, termination, applicationSpecificInformation, virtualMemoryRegionInfo, faultingThread,
            lastExceptionBacktrace
    }

    public static let directories: [URL] = FileManager.default.urls(for: .libraryDirectory, in: [.userDomainMask, .localDomainMask]).map { library in
        library.appending(components: "Logs", "DiagnosticReports", directoryHint: .isDirectory)
    }

    public let url: URL
    public let kind: Kind
    public let date: Date
    public let pid: pid_t
    public internal(set) var launched: Date?
    var launchRange: Range<Duration>? = nil
    public internal(set) var name: String?
    public internal(set) var executable: String?
    public internal(set) var coalition: String?
    public internal(set) var bundleIdentifier: String?
    public internal(set) var event: String?
    public internal(set) var exception: Exception?
    public internal(set) var termination: Termination?
    public internal(set) var applicationSpecificInformation: [String: [String]]?
    public internal(set) var virtualMemoryRegionInfo: String?
    public internal(set) var faultingThread: [StackFrame]?
    public internal(set) var lastExceptionBacktrace: [StackFrame]?
}

extension CrashReport {
    private static let decoder = JSONDecoder(dateDecodingStrategy: .custom { decoder in try AnalyticsReport.Body.Launch(from: decoder).date })

    // --- [DECODING]

    public init?(contentsOf file: URL) throws(FileError) {
        switch try Self.decoded(from: file) {
        case let report?: self = report
        case nil: return nil
        }
    }

    private init?(_ header: AnalyticsReport.Header, _ body: AnalyticsReport.Body, from file: URL) throws(any Error) {
        let identifiers = Set([header.bundleID, body.bundleInfo?[kCFBundleIdentifierKey as String]].compactMap(\.self))
        switch (body.isSimulated?.value, identifiers.count) {
        case (true?, _): return nil
        case (_, 2...): throw DecodingError.dataCorrupted(.init(codingPath: [AnalyticsReport.Header.CodingKeys.bundleID], debugDescription: "Conflicting bundle identifiers"))
        case (_, _):
            self.init(
                url: file, kind: .crash, date: body.captureTime, pid: body.pid, launched: body.procLaunch?.date, launchRange: body.procLaunch?.range, name: body.procName, executable: body.procPath,
                coalition: body.coalitionName, bundleIdentifier: identifiers.first, exception: body.exception, termination: body.termination, applicationSpecificInformation: body.asi,
                virtualMemoryRegionInfo: body.vmRegionInfo, faultingThread: body.threads?.first { thread in thread.triggered == true }?.frames.map(body.stack),
                lastExceptionBacktrace: body.lastExceptionBacktrace.map(body.stack))
        }
    }

    private init(_ kind: Kind, text: String, from file: URL) throws(any Error) {
        let lines = text.matches(of: /^([^:\n]+):[ \t]*(.*)$/.anchorsMatchLineEndings())
        let fields = Dictionary(lines.compactMap { line in TextField(rawValue: String(line.output.1)).map { field in (field, String(line.output.2)) } }) { first, _ in first }
        func value<Value>(_ field: TextField, _ read: (String) throws(any Error) -> Value?) throws(any Error) -> Value {
            switch try fields[field].map({ text in (text, try read(text)) }) {
            case (_, let value?)?: value
            case (let text, nil)?: throw DecodingError.dataCorrupted(.init(codingPath: [field], debugDescription: "\(text) cannot be read"))
            case nil: throw DecodingError.keyNotFound(field, .init(codingPath: [], debugDescription: "Missing \(field.rawValue)"))
            }
        }
        try self.init(
            url: file, kind: kind, date: value(.dateTime) { text in try AnalyticsReport.Body.Launch(text, at: [TextField.dateTime]).date }, pid: value(.pid) { text in pid_t(text) },
            name: fields[.command], executable: fields[.path], bundleIdentifier: fields[.identifier], event: fields[.event])
    }

    private static func decoded(from file: URL, matching revision: Stat.Revision? = nil) throws(FileError) -> Self? {
        let kind: Kind
        switch (file.pathExtension, Kind(rawValue: file.pathExtension)) {
        case ("ips", _): kind = .crash
        case (_, let text?) where text != .crash: kind = text
        case (_, _): return nil
        }
        return try FileError.ifPresent(file) { () throws(any Error) -> Self? in
            let input = OwnedFileDescriptor(try FileDescriptor.open(file.localPath, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec]))
            defer { extendLifetime(input) }
            let stat = try input.descriptor.stat()
            let opened = stat.revision
            let size = try Errno.require(Int(exactly: stat.size), or: .overflow)
            let length: Int
            switch stat.type {
            case .regular where revision == nil || revision == opened: length = kind == .crash || kind == .diag ? size : min(stat.preferredIOBlockSize, size)
            default: return nil
            }
            let data = try input.descriptor.readData(fromAbsoluteOffset: 0, length: length)
            let current = try input.descriptor.stat().revision
            let named = try file.status(followingLinks: false)?.revision
            switch (kind, data.first == UInt8(ascii: "{")) {
            case _ where current != opened || named != opened: return nil
            case _ where data.count != length: throw Errno.ioError
            case (.crash, _), (.diag, true):
                let lines = data.split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false)
                let header = try decoder.decode(AnalyticsReport.Header.self, from: lines[0])
                return try header.bugType == "309" ? Self(header, decoder.decode(AnalyticsReport.Body.self, from: lines.dropFirst().first ?? Data()), from: file) : nil
            case (.hang, _), (.diag, false), (.spin, _): return try Self(kind, text: String(decoding: data, as: UTF8.self), from: file)
            }
        }.flatMap(\.self)
    }

    // --- [MATCHING]

    public func isWritten(by process: ProcessInstance) -> Bool { pid == process.pid && (launchRange?.contains(.microseconds(process.started)) ?? (kind != .crash && process.startDate <= date)) }

    public func isWritten(by bundle: Bundle) -> Bool { isWritten(by: bundle.executableURL, identifier: bundle.bundleIdentifier) }

    package func isWritten(by executableURL: URL?, identifier: String?) -> Bool {
        let isIdentified = bundleIdentifier == identifier
        switch (executable.map { path in FilePath(path) }, executableURL.flatMap { url in FilePath(url) }) {
        case (let reported?, let installed?) where reported.isAbsolute && installed.isAbsolute:
            let (written, components) = (reported.components, installed.components)
            switch written.firstIndex(of: "*") {
            case nil: return written.elementsEqual(components) && (bundleIdentifier == nil || isIdentified)
            case let marker?:
                let (prefix, suffix) = (written[..<marker], written[marker...].dropFirst())
                let hidesHome = prefix.starts(with: ["Users", "USER"]) && components.first == "Users"
                let matchesPrefix = hidesHome ? components.dropFirst(2).starts(with: prefix.dropFirst(2)) : components.starts(with: prefix)
                return bundleIdentifier != nil && isIdentified && !suffix.isEmpty && components.count >= written.count && matchesPrefix && components.suffix(suffix.count).elementsEqual(suffix)
            }
        case (_, _): return false
        }
    }

    // --- [HISTORY]

    public static func reports(
        since earliest: Date = .distantPast, before latest: Date = .distantFuture, limit: Int = .max, in directories: [URL] = directories, where matches: (Self) -> Bool = { _ in true }
    ) -> (reports: [Self], failures: [FileError]) {
        let listed = directories.flatMap { directory in directory.entries() }
        let count = min(max(0, limit), listed.count)
        return listed.chunks(ofCount: max(1, count)).reduce(into: (reports: [Self](), failures: [FileError]())) { held, batch in
            let reads = batch.compactMap { file, status in read(file, status, since: earliest, before: latest) }
            let found = reads.compactMap { read in read.success }.filter(matches)
            held.reports = chain(held.reports, found).min(count: count) { first, second in first.date > second.date }
            held.failures += reads.compactMap { read in read.failure }
        }
    }

    private static func read(_ file: URL, _ status: Result<Stat?, FileError>, since earliest: Date, before latest: Date = .distantFuture) -> Result<Self, FileError>? {
        let read = status.flatMap { stat -> Result<Self?, FileError> in
            let isWanted = stat.map { stat in stat.type == .regular && stat.modificationDate >= earliest && stat.modificationDate < latest } == true
            return Result { () throws(FileError) in try isWanted ? decoded(from: file, matching: stat?.revision) : nil }
        }
        return switch read {
        case .success(let report): report.map(Result.success)
        case .failure(let failure): .failure(failure)
        }
    }

    // --- [STREAM]

    public static func written(since earliest: Date, in directory: URL = directories[0]) -> some AsyncSequence<Result<Self, FileError>, FileError> & Sendable {
        let directory = (try? directory.canonical()) ?? directory
        let folder = FilePath(directory)
        let seen = Mutex<[String: Stat.Revision]>([:])
        return FileEvent.events(of: [directory]).flatMap { batch in
            let isFull = batch.needsRescan || batch.events.isEmpty || batch.events.contains { event in event.path == folder }
            let changed = batch.events.lazy.filter { event in
                !event.flags.isDisjoint(with: [.itemCreated, .itemRenamed, .itemModified, .itemCloned, .itemInodeMetaMod, .itemRemoved]) && event.path.removingLastComponent() == folder
                    && event.path.lastComponent?.string.first != "."
            }.map(\.url).uniqued()
            let listed = directory.entries(among: isFull ? nil : Array(changed))
            let isComplete = isFull && listed.allSatisfy { _, status in status.failure == nil }
            let isPresent = Dictionary(listed.compactMap { file, status in status.success.map { stat in (file.lastPathComponent, stat != nil) } }) { _, last in last }
            let unread = seen.withLock { seen in
                seen = seen.filter { name, _ in isPresent[name] ?? !isComplete }
                return listed.filter { file, status in status.success.map { stat in stat != nil && stat?.revision != seen[file.lastPathComponent] } ?? true }
            }
            return unread.async
        }.compactMap { file, status in
            let report = read(file, status, since: earliest)
            switch (status, report) {
            case (.success(let stat?), .success?): seen.withLock { seen in seen[file.lastPathComponent] = stat.revision }
            default: ()
            }
            return report
        }
    }
}

private enum AnalyticsReport {
    struct Header: Decodable {
        enum CodingKeys: String, CodingKey {
            case bugType = "bug_type"
            case bundleID
        }

        let bugType: String
        let bundleID: String?
    }

    struct Body: Decodable {
        struct Launch: Decodable {
            let range: Range<Duration>

            init(from decoder: any Decoder) throws(any Error) { try self.init(decoder.singleValueContainer().decode(String.self), at: decoder.codingPath) }

            init(_ text: String, at path: [any CodingKey]) throws(DecodingError) {
                let fraction = text.drop { character in character != "." }.dropFirst().prefix(while: \.isNumber)
                let width: Duration = fraction.reduce(Duration.seconds(1)) { width, _ in width / 10 }
                let whole: Date? = text.replacing(".\(fraction)", with: "").wholeMatch(of: Date.ISO8601FormatStyle(dateTimeSeparator: .space))?.output
                switch (whole, Int("0\(fraction)")) {
                case (let whole?, let count?) where width > .zero:
                    let start = Duration.seconds(whole.timeIntervalSince1970) + width * count
                    range = start..<start + width
                default: throw .dataCorrupted(.init(codingPath: path, debugDescription: "\(text) is no timestamp"))
                }
            }

            var date: Date { Date(timeIntervalSince1970: range.lowerBound / .seconds(1)) }
        }

        struct Simulation: Decodable {
            let value: Bool

            init(from decoder: any Decoder) throws(any Error) {
                let field = try decoder.singleValueContainer()
                let flag = try field.decodeIfMatching(Bool.self) ?? field.decodeIfMatching(Int.self).map { $0 > 0 } ?? Bool(field.decode(String.self))
                value =
                    switch flag {
                    case let value?: value
                    case nil: throw DecodingError.dataCorruptedError(in: field, debugDescription: "Expected a Boolean simulation flag")
                    }
            }
        }

        struct Frame: Decodable {
            let imageIndex: Int
            let imageOffset: UInt64
            let symbol: String?
            let symbolLocation: UInt64?
        }

        struct Thread: Decodable {
            let triggered: Bool?
            let frames: [Frame]?
        }

        struct Image: Decodable { let name: String? }

        let pid: pid_t
        let captureTime: Date
        let isSimulated: Simulation?
        let procName: String?
        let procPath: String?
        let procLaunch: Launch?
        let coalitionName: String?
        let bundleInfo: [String: String]?
        let exception: CrashReport.Exception?
        let termination: CrashReport.Termination?
        let asi: [String: [String]]?
        let vmRegionInfo: String?
        let threads: [Thread]?
        let lastExceptionBacktrace: [Frame]?
        let usedImages: [Image]?

        func stack(_ frames: [Frame]) -> [StackFrame] {
            frames.map { frame in
                StackFrame(
                    image: usedImages.flatMap { images in images.indices.contains(frame.imageIndex) ? images[frame.imageIndex].name : nil }, imageOffset: frame.imageOffset, symbol: frame.symbol,
                    symbolLocation: frame.symbolLocation)
            }
        }
    }
}

private enum TextField: String, CodingKey {
    case command = "Command"
    case path = "Path"
    case identifier = "Identifier"
    case event = "Event"
    case pid = "PID"
    case dateTime = "Date/Time"
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    public func crashReport(
        within limit: Duration = .seconds(60), in directory: URL = CrashReport.directories[0], clock: some Clock<Duration> = SuspendingClock()
    ) async throws(ProcessError) -> CrashReport {
        try ProcessError.checkCancellation()
        let found = try await Task.withDeadline(in: limit, clock: clock) { () async throws(ProcessError) -> CrashReport? in
            try await ProcessError.catching {
                try await CrashReport.written(since: startDate, in: directory).compactMap { read -> CrashReport? in
                    switch read {
                    case .success(let report): return report
                    case .failure(.invalidPath(let url)) where url == directory: throw FileError.invalidPath(url)
                    case .failure(.cocoa(let error)) where error.filePath == directory.path(percentEncoded: false): throw FileError.cocoa(error)
                    case .failure(.system(let error, let path)) where path == FilePath(directory): throw FileError.system(error, at: path)
                    case .failure: return nil
                    }
                }.first { report in report.kind == .crash && report.isWritten(by: self) }
            }
        }
        return switch found {
        case let report??: report
        case .some(nil): throw .cancelled
        case nil: throw .timedOut(limit)
        }
    }
}
