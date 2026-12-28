internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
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
    var launchResolution: Duration?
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

// --- [SOURCES]

private struct AnalyticsReport {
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
            let date: Date
            let resolution: Duration

            init(from decoder: any Decoder) throws(any Error) {
                let value = try decoder.singleValueContainer()
                let text = try value.decode(String.self)
                date = try value.decode(Date.self)
                let fraction = text.split(separator: ".", maxSplits: 1).dropFirst().first?.prefix(while: \.isNumber) ?? ""
                resolution = fraction.reduce(Duration.seconds(1)) { interval, _ in interval / 10 }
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
        let isSimulated: Int?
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

private struct WrittenFile: Equatable, Sendable {
    let url: URL
    let identity: Stat.Identity
    let size: Int64
    let modified: Duration

    init(_ url: URL, _ stat: Stat) { (self.url, identity, size, modified) = (url, stat.identity, stat.size, Duration(stat.st_mtim)) }
}

private enum TextField: String, CodingKey {
    case command = "Command"
    case path = "Path"
    case identifier = "Identifier"
    case event = "Event"
    case pid = "PID"
    case dateTime = "Date/Time"
}

extension CrashReport {

    // --- [DECODING]

    private static let decoder = JSONDecoder(dateDecodingStrategy: .custom { decoder in try Self.date(decoder.singleValueContainer().decode(String.self), at: decoder.codingPath) })
    private static let dateTime = Date.ISO8601FormatStyle(dateTimeSeparator: .space)

    public init?(contentsOf file: URL) throws(FileError) {
        switch try Self.decoded(from: file) {
        case let report?: self = report
        case nil: return nil
        }
    }

    private static func decoded(from file: URL, matching revision: WrittenFile? = nil) throws(FileError) -> Self? {
        let kind: Kind
        switch (file.pathExtension, Kind(rawValue: file.pathExtension)) {
        case ("ips", _): kind = .crash
        case (_, let text?) where text != .crash: kind = text
        case (_, _): return nil
        }
        return try FileError.ifPresent(file) { () throws(any Error) -> Self? in
            let input = OwnedFileDescriptor(try FileDescriptor.open(file.localPath, .readOnly, options: [.nonBlocking, .closeOnExec]))
            let stat = try input.descriptor.stat()
            let opened = WrittenFile(file, stat)
            let length: Int
            switch stat.type {
            case .regular where revision == nil || revision == opened: length = kind == .crash ? Int(opened.size) : min(1 << 14, Int(opened.size))
            default: return nil
            }
            let data = try input.descriptor.readData(fromAbsoluteOffset: 0, length: length)
            let current = try WrittenFile(file, input.descriptor.stat())
            switch (kind, data.first == UInt8(ascii: "{")) {
            case _ where current != opened: return nil
            case _ where data.count != length: throw Errno.ioError
            case (.crash, _), (.diag, true):
                let lines = data.split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false)
                let header = try decoder.decode(AnalyticsReport.Header.self, from: lines[0])
                return try header.bugType == "309" ? Self(header, decoder.decode(AnalyticsReport.Body.self, from: lines.dropFirst().first ?? Data()), from: file) : nil
            case (.hang, _), (.diag, false), (.spin, _): return try Self(kind, text: String(decoding: data, as: UTF8.self), from: file)
            }
        }.flatMap(\.self)
    }

    private init?(_ header: AnalyticsReport.Header, _ body: AnalyticsReport.Body, from file: URL) throws(any Error) {
        let identifiers = Set([header.bundleID, body.bundleInfo?[kCFBundleIdentifierKey as String]].compactMap(\.self))
        switch (body.isSimulated ?? 0, identifiers.count) {
        case (1..., _): return nil
        case (_, 2...): throw DecodingError.dataCorrupted(.init(codingPath: [AnalyticsReport.Header.CodingKeys.bundleID], debugDescription: "Conflicting bundle identifiers"))
        case (_, _):
            self.init(
                url: file, kind: .crash, date: body.captureTime, pid: body.pid, launched: body.procLaunch?.date, launchResolution: body.procLaunch?.resolution, name: body.procName,
                executable: body.procPath, coalition: body.coalitionName, bundleIdentifier: identifiers.first, exception: body.exception, termination: body.termination,
                applicationSpecificInformation: body.asi, virtualMemoryRegionInfo: body.vmRegionInfo,
                faultingThread: body.threads?.first { thread in thread.triggered == true }?.frames.map(body.stack), lastExceptionBacktrace: body.lastExceptionBacktrace.map(body.stack))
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
            url: file, kind: kind, date: value(.dateTime) { text in try Self.date(text, at: [TextField.dateTime]) }, pid: value(.pid) { text in pid_t(text) }, name: fields[.command],
            executable: fields[.path], bundleIdentifier: fields[.identifier], event: fields[.event])
    }

    private static func date(_ text: String, at path: [any CodingKey]) throws(any Error) -> Date {
        switch text.wholeMatch(of: dateTime)?.output {
        case let date?: date
        case nil: throw DecodingError.dataCorrupted(.init(codingPath: path, debugDescription: "\(text) is no capture time"))
        }
    }

    // --- [MATCHING]

    public func isWritten(by process: ProcessInstance) -> Bool {
        let (stated, started) = ((launched ?? date).timeIntervalSince1970, Duration.microseconds(process.started))
        let instant = Duration.microseconds((stated * Double(USEC_PER_SEC)).rounded())
        return switch (pid == process.pid, launched, kind) {
        case (false, _, _), (true, nil, .crash): false
        case (true, .some, _): (instant..<instant + (launchResolution ?? .seconds(1))).contains(started)
        case (true, nil, _): instant >= started
        }
    }

    public func isWritten(by bundle: Bundle) -> Bool {
        let isIdentified = bundleIdentifier == bundle.bundleIdentifier
        switch (executable.map { path in FilePath(path) }, bundle.executablePath.map { path in FilePath(path) }) {
        case (let reported?, let installed?) where reported.isAbsolute:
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
        let listed = directories.flatMap { directory in files(in: directory, since: earliest, before: latest) }
        let count = min(max(0, limit), listed.count)
        return listed.chunks(ofCount: max(1, count)).reduce(into: (reports: [Self](), failures: [FileError]())) { held, files in
            let reads = files.compactMap(read)
            let found = reads.compactMap { read in read[case: \.success] }.filter(matches)
            held.reports = chain(held.reports, found).min(count: count) { first, second in first.date > second.date }
            held.failures += reads.compactMap { read in read[case: \.failure] }
        }
    }

    private static func files(in directory: URL, since earliest: Date, before latest: Date = .distantFuture) -> [Result<WrittenFile, FileError>] {
        let listed = Result { () throws(FileError) in
            try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [], options: .skipsHiddenFiles) } ?? []
        }
        return switch listed {
        case .success(let files): Self.files(among: files, since: earliest, before: latest)
        case .failure(let failure): [.failure(failure)]
        }
    }

    private static func files(among files: some Sequence<URL>, since earliest: Date, before latest: Date = .distantFuture) -> [Result<WrittenFile, FileError>] {
        files.compactMap { file in
            Result { () throws(FileError) -> WrittenFile? in
                switch try file.status(followingLinks: false) {
                case let stat? where stat.type == .regular:
                    let written = WrittenFile(file, stat)
                    let date = Date(timeIntervalSince1970: written.modified / .seconds(1))
                    return date >= earliest && date < latest ? written : nil
                default: return nil
                }
            }.present()
        }
    }

    private static func read(_ file: Result<WrittenFile, FileError>) -> Result<Self, FileError>? {
        file.flatMap { file in Result { () throws(FileError) in try decoded(from: file.url, matching: file) } }.present()
    }

    // --- [STREAM]

    public static func written(since earliest: Date, in directory: URL = directories[0]) -> some AsyncSequence<Result<Self, FileError>, FileError> & Sendable {
        let folder = directory.filePath
        let seen = Mutex<[URL: WrittenFile]>([:])
        let changed: @Sendable (FileEvent) -> Bool = { event in
            event.flags.contains(.itemIsFile) && !event.flags.isDisjoint(with: [.itemCreated, .itemRenamed, .itemModified, .itemRemoved]) && event.path.removingLastComponent() == folder
                && event.path.lastComponent?.string.first != "."
        }
        return FileEvent.events(of: [directory]).flatMap { batch in
            let paths: Set<URL> = batch.needsRescan ? [] : Set(batch.events.lazy.filter(changed).map(\.url))
            let written = batch.needsRescan ? files(in: directory, since: earliest) : files(among: paths, since: earliest)
            let current = Set(written.compactMap { file in file[case: \.success]?.url })
            let unread = seen.withLock { seen in
                switch batch.needsRescan {
                case true where !written.contains(where: { file in file[case: \.failure] != nil }): seen = seen.filter { current.contains($0.key) }
                case false: paths.subtracting(current).forEach { path in seen[path] = nil }
                case true: break
                }
                return written.filter { file in file[case: \.success].map { file in seen[file.url] != file } ?? true }
            }
            return unread.async
        }.compactMap { file in
            let report = read(file)
            switch (file, report) {
            case (.success(let file), .success?): seen.withLock { $0[file.url] = file }
            default: break
            }
            return report
        }
    }
}

extension ProcessInstance {
    public func crashReport(
        within limit: Duration = .seconds(60), in directory: URL = CrashReport.directories[0], clock: some Clock<Duration> = SuspendingClock()
    ) async throws(ProcessError) -> CrashReport {
        let found = try await Task.withDeadline(in: limit, clock: clock) { () async throws(ProcessError) -> CrashReport? in
            try await ProcessError.catching {
                try await CrashReport.written(since: startDate, in: directory).compactMap { read -> CrashReport? in
                    switch read {
                    case .success(let report): return report
                    case .failure(.cocoa(let error)) where error.filePath == directory.path(percentEncoded: false): throw FileError.cocoa(error)
                    case .failure(.system(let error, let path)) where path == directory.filePath: throw FileError.system(error, at: path)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result {
    func present<Value>() -> Result<Value, Failure>? where Success == Value? {
        switch self {
        case .success(let value): value.map(Result<Value, Failure>.success)
        case .failure(let error): .failure(error)
        }
    }
}
