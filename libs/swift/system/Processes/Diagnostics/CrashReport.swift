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

        fileprivate init?(file: URL) {
            switch file.pathExtension {
            case "ips": self = .crash
            case Self.crash.rawValue: return nil
            case let suffix: self.init(rawValue: suffix)
            }
        }
    }

    public struct Exception: Codable, Hashable, Sendable {
        public let type: String
        public let signal: String?
        public let subtype: String?
        public let message: String?
        public let codes: String?
        public let rawCodes: [Int64]?
    }

    public struct Termination: Codable, Hashable, Sendable {
        public let namespace: String
        public let code: UInt64?
        public let indicator: String?
        public let byProc: String?
        public let byPid: pid_t?
        public let reasons: [String]?
        public let details: [String]?
    }

    private enum CodingKeys: CodingKey {
        case url, kind, date, pid, incidentID, bootSessionUUID, startAbsoluteTime, exitAbsoluteTime, launched, name, executable, coalition, bundleIdentifier, codeSigningID, responsiblePID,
            responsibleProcess, event, exception, termination, applicationSpecificInformation, virtualMemoryRegionInfo, faultingThread, lastExceptionBacktrace
    }

    public static let directories: [URL] = FileManager.default.urls(for: .libraryDirectory, in: [.userDomainMask, .localDomainMask]).map { library in
        library.appending(components: "Logs", "DiagnosticReports", directoryHint: .isDirectory)
    }

    public let url: URL
    public let kind: Kind
    public let date: Date
    public let pid: pid_t
    public internal(set) var incidentID: UUID?
    public internal(set) var bootSessionUUID: UUID?
    public internal(set) var startAbsoluteTime: UInt64?
    public internal(set) var exitAbsoluteTime: UInt64?
    public internal(set) var launched: Date?
    var launchRange: Range<Duration>?
    public internal(set) var name: String?
    public internal(set) var executable: String?
    public internal(set) var coalition: String?
    public internal(set) var bundleIdentifier: String?
    public internal(set) var codeSigningID: String?
    public internal(set) var responsiblePID: pid_t?
    public internal(set) var responsibleProcess: String?
    public internal(set) var event: String?
    public internal(set) var exception: Exception?
    public internal(set) var termination: Termination?
    public internal(set) var applicationSpecificInformation: [String: [String]]?
    public internal(set) var virtualMemoryRegionInfo: String?
    public internal(set) var faultingThread: [StackFrame]?
    public internal(set) var lastExceptionBacktrace: [StackFrame]?
}

extension CrashReport {
    private static let decoder = JSONDecoder()

    // --- [DECODING] --------------------------------------------------------------------

    public init?(contentsOf file: URL) throws(FileError) {
        switch try Self.decoded(from: file) {
        case let report?: self = report
        case nil: return nil
        }
    }

    private init?(_ body: AnalyticsReport, from file: URL, bundleID: String?, incidentID: UUID?, name: String?) throws(DecodingError) {
        let bundle = body.bundleInfo?.identifier
        switch (bundleID, bundle) {
        case _ where body.isSimulated?.value == true: return nil
        case (let declared?, let recorded?) where declared != recorded:
            throw DecodingError.dataCorrupted(.init(codingPath: [AnalyticsReport.Header.CodingKeys.bundleID], debugDescription: "Conflicting bundle identifiers"))
        default:
            self.init(
                url: file, kind: .crash, date: body.captureTime.date, pid: body.pid, incidentID: body.incident ?? incidentID, bootSessionUUID: body.bootSessionUUID,
                startAbsoluteTime: body.procStartAbsTime, exitAbsoluteTime: body.procExitAbsTime, launched: body.procLaunch?.date, launchRange: body.procLaunch?.range, name: body.procName ?? name,
                executable: body.procPath, coalition: body.coalitionName, bundleIdentifier: bundleID ?? bundle, codeSigningID: body.codeSigningID, responsiblePID: body.responsiblePid,
                responsibleProcess: body.responsibleProc, exception: body.exception, termination: body.termination, applicationSpecificInformation: body.asi,
                virtualMemoryRegionInfo: body.vmRegionInfo ?? body.vmregioninfo, faultingThread: body.crashingFrames.map(body.stack),
                lastExceptionBacktrace: body.lastExceptionBacktrace.map(body.stack))
        }
    }

    private init(_ kind: Kind, fields: [TextField: String], from file: URL) throws(DecodingError) {
        func required(_ field: TextField) throws(DecodingError) -> String {
            try DecodingError.require(fields[field], or: .keyNotFound(field, .init(codingPath: [], debugDescription: "Missing \(field.rawValue)")))
        }
        let date = try AnalyticsReport.Timestamp(required(.dateTime), at: [TextField.dateTime]).date
        let pid = try required(.pid)
        try self.init(
            url: file, kind: kind, date: date, pid: DecodingError.require(pid_t(pid), or: .dataCorrupted(.init(codingPath: [TextField.pid], debugDescription: "Invalid PID \(pid)"))),
            incidentID: fields[.incident].flatMap(UUID.init(uuidString:)), name: fields[.command], executable: fields[.path], bundleIdentifier: fields[.identifier],
            codeSigningID: fields[.codeSigningID], event: fields[.event])
    }

    private static func decoded(from file: URL, matching revision: Stat.Revision? = nil) throws(FileError) -> Self? {
        try Kind(file: file).flatMap { kind throws(FileError) in
            try FileError.ifPresent(file) { () throws(any Error) -> Self? in
                let input = try FileDescriptor.open(file.localPath, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec])
                return try input.closeAfter {
                    let stat = try input.stat()
                    switch stat.type {
                    case .regular where revision == nil || revision == stat.revision:
                        let report = Result { try Self(kind, from: file, reading: input, stat: stat) }
                        let current = try input.stat().revision
                        let named = try file.status(followingLinks: false)?.revision
                        return try current == stat.revision && named == current ? report.get() : nil
                    default: return nil
                    }
                }
            }.flatMap(\.self)
        }
    }

    private init?(_ kind: Kind, from file: URL, reading input: FileDescriptor, stat: Stat) throws(any Error) {
        let size = try Errno.require(Int(exactly: stat.size), or: .overflow)
        let block = max(1, stat.preferredIOBlockSize)
        var offsets = stride(from: 0, to: size, by: block).makeIterator()
        func nextBlock() throws(any Error) -> Data? {
            try FileError.checkCancellation()
            return try offsets.next().map { offset in
                let length = min(size - offset, block)
                let data = try input.readData(fromAbsoluteOffset: Int64(offset), length: length)
                try Errno.require(data.count == length, .ioError)
                return data
            }
        }
        var data = try nextBlock() ?? Data()
        let newline = UInt8(ascii: "\n")
        var start = data.startIndex
        func nextLine() throws(any Error) -> Data? {
            var end = data[start...].firstIndex(of: newline)
            while end == nil, let chunk = try nextBlock() {
                end = chunk.firstIndex(of: newline).map { index in data.count + index }
                data.append(chunk)
            }
            defer { start = end.map { $0 + 1 } ?? data.endIndex }
            return start < data.endIndex ? data[start..<(end ?? data.endIndex)] : nil
        }
        switch kind {
        case .diag where data.first(where: { !Unicode.Scalar($0).properties.isWhitespace }) == UInt8(ascii: "{"), .crash:
            switch try Self.decoder.decode(AnalyticsReport.Header.self, from: nextLine() ?? Data()) {
            case .other: return nil
            case .crash(let bundle, let incident, let name):
                while let chunk = try nextBlock() { data.append(chunk) }
                let body = try Self.decoder.decode(AnalyticsReport.self, from: data[start...])
                try self.init(body, from: file, bundleID: bundle, incidentID: incident, name: name)
            }
        case .diag, .hang, .spin:
            var fields: [TextField: String] = [:]
            header: while let bytes = try nextLine() {
                let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let parts: [Substring] = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                switch (parts.first.flatMap { TextField(rawValue: String($0)) }, parts.dropFirst().first) {
                case (let key?, let value?) where fields[key] == nil: fields[key] = String(value.drop(while: \.isWhitespace))
                case (_, nil) where !line.isEmpty || fields[.event] != nil && fields[.pid] != nil && fields[.dateTime] != nil: break header
                default: continue
                }
            }
            try self.init(kind, fields: fields, from: file)
        }
    }

    // --- [MATCHING] --------------------------------------------------------------------

    public func isWritten(by process: ProcessInstance) -> Bool { pid == process.pid && (launchRange?.contains(.microseconds(process.started)) ?? (kind != .crash && process.startDate <= date)) }

    public func isWritten(by bundle: Bundle) -> Bool { isWritten(by: bundle.executableURL, identifier: bundle.bundleIdentifier) }

    public func isWritten(by executableURL: URL?, identifier: String?) -> Bool {
        let isIdentified = bundleIdentifier == identifier
        switch (executable.map { path in FilePath(path) }, executableURL.flatMap { url in FilePath(url) }) {
        case (let reported?, let installed?) where reported.isAbsolute && installed.isAbsolute:
            let (written, components) = (reported.components, installed.components)
            switch written.firstIndex(of: "*") {
            case nil: return written.elementsEqual(components) && (bundleIdentifier == nil || isIdentified)
            case let marker?:
                let (prefix, suffix) = (written[..<marker], written[marker...].dropFirst())
                let home: [FilePath.Component] = ["Users", "USER"]
                let hidden = prefix.starts(with: home) && components.first == home.first ? home.count : 0
                let matchesPrefix = components.dropFirst(hidden).starts(with: prefix.dropFirst(hidden))
                return bundleIdentifier != nil && isIdentified && !suffix.isEmpty && components.count >= written.count && matchesPrefix && components.suffix(suffix.count).elementsEqual(suffix)
            }
        case (_, _): return false
        }
    }

    // --- [HISTORY] ---------------------------------------------------------------------

    public static func reports(
        since earliest: Date = .distantPast, before latest: Date = .distantFuture, limit: Int = .max, in directories: [URL] = directories, where matches: (Self) -> Bool = { _ in true }
    ) -> (reports: [Self], failures: [FileError]) {
        let listed = directories.uniqued().flatMap { directory in directory.entries { file in Kind(file: file) != nil } }
        let count = min(max(0, limit), listed.count)
        return listed.chunks(ofCount: max(1, count)).reduce(into: (reports: [Self](), failures: [FileError]())) { held, batch in
            let reads = batch.compactMap { file, status in read(file, status, since: earliest, before: latest) }
            let found = reads.compactMap { read in read.success }.filter(matches)
            held.reports = chain(held.reports, found).min(count: count) { first, second in first.date > second.date }
            held.failures += reads.compactMap { read in read.failure }
        }
    }

    private static func read(_ file: URL, _ status: Result<Stat?, FileError>, since earliest: Date, before latest: Date = .distantFuture) -> Result<Self, FileError>? {
        do throws(FileError) {
            return switch try status.get() {
            case let stat? where stat.type == .regular && stat.modificationDate >= earliest && stat.modificationDate < latest: try decoded(from: file, matching: stat.revision).map(Result.success)
            default: nil
            }
        } catch { return .failure(error) }
    }

    // --- [STREAM] ----------------------------------------------------------------------

    public static func written(since earliest: Date, in directory: URL) -> some AsyncSequence<Result<Self, FileError>, FileError> & Sendable { written(since: earliest, in: [directory]) }

    public static func written(since earliest: Date, in directories: [URL] = directories) -> some AsyncSequence<Result<Self, FileError>, FileError> & Sendable {
        observations(since: earliest, in: directories).map { observation in observation.result }
    }

    fileprivate static func observations(since earliest: Date, in directories: [URL]) -> some AsyncSequence<(result: Result<Self, FileError>, isDirectory: Bool), FileError> & Sendable {
        PerIterator {
            let folders = directories.map { $0.resolvingSymlinksInPath() }.uniqued(on: { FilePath($0) })
            let seen = Mutex<[URL: Stat.Revision]>([:])
            return FileEvent.events(of: folders).flatMap { batch in
                let full = batch.needsRescan || batch.events.isEmpty
                var listed = folders.flatMap { directory in
                    let folder = FilePath(directory)
                    let rescan = full || batch.events.contains { $0.path == folder }
                    let changed =
                        rescan
                        ? nil
                        : Array(
                            batch.events.lazy.filter { event in event.path.removingLastComponent() == folder && event.path.lastComponent?.string.first != "." && !event.flags.contains(.historyDone) }
                                .map(\.path.url).uniqued())
                    let entries = directory.entries(among: changed) { file in Kind(file: file) != nil }
                    switch changed {
                    case nil where entries.allSatisfy({ _, status in status.failure == nil }):
                        let present = Set(entries.map(\.url))
                        seen.withLock { seen in seen = seen.filter { url, _ in FilePath(url)?.removingLastComponent() != folder || present.contains(url) } }
                    default: break
                    }
                    return entries
                }
                _ = listed.partition { entry in entry.status.failure != nil && folders.contains(entry.url) }
                return listed.async
            }.compactMap { file, status -> (result: Result<Self, FileError>, isDirectory: Bool)? in
                switch status {
                case .success(nil):
                    seen.withLock { seen in seen[file] = nil }
                    return nil
                case .failure(let error): return (.failure(error), folders.contains(file))
                case .success(let stat?):
                    let previous = seen.withLock { seen in seen[file] }
                    let report = previous == stat.revision ? nil : read(file, status, since: earliest)
                    switch report {
                    case .success?: seen.withLock { seen in seen[file] = stat.revision }
                    default: break
                    }
                    return report.map { result in (result, false) }
                }
            }
        }
    }
}

private struct AnalyticsReport: Decodable {
    enum Header: Decodable {
        enum CodingKeys: String, CodingKey {
            case bugType = "bug_type"
            case bundleID
            case incidentID = "incident_id"
            case name
            case appName = "app_name"
        }

        case crash(bundleID: String?, incidentID: UUID?, name: String?)
        case other

        init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self =
                try fields.decode(String.self, forKey: .bugType) == "309"
                ? .crash(
                    bundleID: fields.decodeIfPresent(String.self, forKey: .bundleID), incidentID: fields.decodeIfPresent(UUID.self, forKey: .incidentID),
                    name: fields.decodeIfPresent(String.self, forKey: .name) ?? fields.decodeIfPresent(String.self, forKey: .appName)) : .other
        }
    }

    struct BundleInfo: Decodable {
        enum CodingKeys: String, CodingKey { case identifier = "CFBundleIdentifier" }
        let identifier: String?
    }

    struct Timestamp: Decodable {
        let range: Range<Duration>

        init(from decoder: any Decoder) throws(any Error) { try self.init(decoder.singleValueContainer().decode(String.self), at: decoder.codingPath) }

        init(_ text: String, at path: [any CodingKey]) throws(DecodingError) {
            let fraction = text.drop(while: { $0 != "." }).dropFirst().prefix(while: \.isNumber)
            let width = fraction.reduce(Duration.seconds(1)) { width, _ in width / 10 }
            let integral = fraction.isEmpty ? text : text.replacingCharacters(in: fraction.startIndex..<fraction.endIndex, with: "0")
            let format = Date.ISO8601FormatStyle(dateTimeSeparator: .space, includingFractionalSeconds: !fraction.isEmpty)
            let seconds = integral.wholeMatch(of: format).flatMap { match in Int64(exactly: match.output.timeIntervalSince1970) }
            switch (seconds, fraction.isEmpty ? 0 : Int(fraction)) {
            case (let seconds?, let count?) where width > .zero:
                let start = Duration.seconds(seconds) + width * count
                range = start..<start + width
            default: throw .dataCorrupted(.init(codingPath: path, debugDescription: "Invalid timestamp \(text)"))
            }
        }

        var date: Date { Date(timeIntervalSince1970: range.lowerBound / .seconds(1)) }
    }

    struct Simulation: Decodable {
        let value: Bool

        init(from decoder: any Decoder) throws(any Error) {
            let field = try decoder.singleValueContainer()
            let flag = try field.decodeIfMatching(Bool.self) ?? field.decodeIfMatching(Int.self).map { $0 > 0 } ?? Bool(field.decode(String.self))
            value = try DecodingError.require(flag, or: .dataCorruptedError(in: field, debugDescription: "Expected a Boolean simulation flag"))
        }
    }

    struct Frame: Decodable {
        let imageIndex: Int
        let imageOffset: UInt64
        let symbol: String?
        let symbolLocation: UInt64?
        let sourceFile: String?
        let sourceLine: Int?
    }

    struct Thread: Decodable {
        let triggered: Bool?
        let frames: [Frame]?
    }

    struct Image: Decodable {
        let name: String?
        let uuid: UUID?
        let path: String?
    }

    let pid: pid_t
    let incident: UUID?
    let bootSessionUUID: UUID?
    let procStartAbsTime: UInt64?
    let procExitAbsTime: UInt64?
    let codeSigningID: String?
    let captureTime: Timestamp
    let isSimulated: Simulation?
    let procName: String?
    let procPath: String?
    let procLaunch: Timestamp?
    let coalitionName: String?
    let bundleInfo: BundleInfo?
    let responsiblePid: pid_t?
    let responsibleProc: String?
    let exception: CrashReport.Exception?
    let termination: CrashReport.Termination?
    let asi: [String: [String]]?
    let vmRegionInfo: String?
    let vmregioninfo: String?
    let faultingThread: Int?
    let threads: [Thread]?
    let lastExceptionBacktrace: [Frame]?
    let usedImages: [Image]?

    var crashingFrames: [Frame]? {
        threads.flatMap { threads in
            faultingThread.flatMap { index in threads.indices.contains(index) ? threads[index].frames : nil } ?? threads.firstNonNil { thread in thread.triggered == true ? thread.frames : nil }
        }
    }

    func stack(_ frames: [Frame]) -> [StackFrame] {
        frames.map { frame in
            let image = usedImages.flatMap { images in images.indices.contains(frame.imageIndex) ? images[frame.imageIndex] : nil }
            return StackFrame(
                image: image?.name, imageOffset: frame.imageOffset, symbol: frame.symbol, symbolLocation: frame.symbolLocation, imageUUID: image?.uuid, imagePath: image?.path,
                sourceFile: frame.sourceFile, sourceLine: frame.sourceLine)
        }
    }
}

private enum TextField: String, CodingKey {
    case command = "Command"
    case path = "Path"
    case identifier = "Identifier"
    case incident = "Incident Identifier"
    case codeSigningID = "Codesigning ID"
    case event = "Event"
    case pid = "PID"
    case dateTime = "Date/Time"
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    public func crashReport(within limit: Duration = .seconds(60), in directory: URL, clock: some Clock<Duration> = SuspendingClock()) async throws(ProcessError) -> CrashReport {
        try await crashReport(within: limit, in: [directory], clock: clock)
    }

    public func crashReport(
        within limit: Duration = .seconds(60), in directories: [URL] = CrashReport.directories, clock: some Clock<Duration> = SuspendingClock()
    ) async throws(ProcessError) -> CrashReport {
        try await ProcessError.withDeadline(in: limit, clock: clock) { () async throws(ProcessError) in
            let found = try await ProcessError.catching {
                try await CrashReport.observations(since: startDate, in: directories).compactMap { result, isDirectory -> CrashReport? in try isDirectory ? result.get() : result.success }.first {
                    report in report.kind == .crash && report.isWritten(by: self)
                }
            }
            return try ProcessError.require(found, or: .cancelled)
        }
    }
}
