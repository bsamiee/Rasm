internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Encoding
public import Files
public import Foundation
internal import MemberwiseInit
public import Subprocess
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct LogLine: Encodable, Sendable {
    @MemberwiseInit(.public) public struct Folder: Codable, Hashable, Sendable {
        public let url: URL
        @Init(default: nil) public let glob: String?
    }

    private struct Record: Decodable { let timestamp: Date }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601)
    fileprivate static let newline = UInt8(ascii: "\n")

    public let file: URL
    public let text: String

    init(file: URL, bytes: some Collection<UInt8>) { (self.file, text) = (file, String(decoding: bytes, as: UTF8.self)) }

    public var timestamp: Date? { Self.timestamp(of: Data(text.utf8)) }

    private static func timestamp(of bytes: Data) -> Date? { Result { try decoder.decode(Record.self, from: bytes) }[case: \.success]?.timestamp }

    fileprivate static func readSize(available: Int64, preferred: Int, buffered: Int, limit: Int) -> Int64 { min(available, Int64(limit - buffered), Int64(max(1, preferred, buffered))) }
}

private final class LinesFromEnd: Sequence, IteratorProtocol {
    private let descriptor: FileDescriptor
    private let maxLineBytes: Int
    private let blockSize: Int
    private var start: Int64
    private var held = Data()
    private(set) var failure: Errno?

    init(of descriptor: FileDescriptor, stat: Stat, maxLineBytes: Int) { (self.descriptor, self.maxLineBytes, start, blockSize) = (descriptor, maxLineBytes, stat.size, stat.preferredIOBlockSize) }

    func next() -> Data? {
        switch (held.lastIndex(of: LogLine.newline), start) {
        case (let newline?, _):
            let line = held[held.index(after: newline)...]
            held = held[..<newline]
            return line
        case (nil, 1...) where held.count < maxLineBytes:
            let length = LogLine.readSize(available: start, preferred: blockSize, buffered: held.count, limit: maxLineBytes)
            do throws(Errno) {
                let bytes = try descriptor.readData(fromAbsoluteOffset: start - length, length: Int(length))
                switch bytes.count {
                case Int(length): held = bytes + held
                default: throw .ioError
                }
                start -= length
                return next()
            } catch {
                (start, held, failure) = (0, Data(), error)
                return nil
            }
        case (nil, _): return held.isEmpty ? nil : exchange(&held, with: Data())
        }
    }
}

private final class FollowedFile: Sequence, IteratorProtocol, Sendable {
    private struct Unread: Sendable {
        var file: URL
        var offset: Int64
        var bytes = Data()
        var isDeleted = false
        var hasFailed = false

        mutating func line(of descriptor: FileDescriptor, maxLineBytes: Int) throws(Errno) -> Data? {
            switch bytes.firstIndex(of: LogLine.newline) {
            case let newline?:
                let line = bytes[..<newline]
                bytes = bytes[bytes.index(after: newline)...]
                return line
            case nil where bytes.count >= maxLineBytes: return exchange(&bytes, with: Data())
            case nil:
                let stat = try descriptor.stat()
                (offset, bytes) = stat.size < offset ? (0, Data()) : (offset, bytes)
                let length = LogLine.readSize(available: stat.size - offset, preferred: stat.preferredIOBlockSize, buffered: bytes.count, limit: maxLineBytes)
                let read = length > 0 ? try descriptor.readData(fromAbsoluteOffset: offset, length: Int(length)) : Data()
                isDeleted = read.isEmpty && stat.linkCount == 0
                file = read.isEmpty ? file : Result(catching: descriptor.path)[case: \.success]?.url ?? file
                offset += Int64(read.count)
                bytes.append(read)
                return read.isEmpty ? nil : try line(of: descriptor, maxLineBytes: maxLineBytes)
            }
        }
    }

    let identity: Stat.Identity
    let end: @Sendable () async -> Void
    private let descriptor: FileDescriptor
    private let maxLineBytes: Int
    private let unread: Mutex<Unread>
    private let writes: Task<Void, Never>

    init?(_ candidate: (url: URL, identity: Stat.Identity), offset: Int64, maxLineBytes: Int, wrote: AsyncStream<Void>.Continuation) throws(any Error) {
        let owner = OwnedFileDescriptor(try FileDescriptor.open(candidate.url.localPath, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec]))
        let stat = try owner.descriptor.stat()
        switch stat.type {
        case .regular where stat.identity == candidate.identity:
            (identity, descriptor, self.maxLineBytes) = (stat.identity, owner.descriptor, maxLineBytes)
            unread = Mutex(Unread(file: candidate.url, offset: offset))
            let watch = owner.watch([.written, .extended, .renamed, .deleted])
            end = watch.end
            writes = Task { await watch.changes.forEach { _ in wrote.yield() } }
        default: return nil
        }
    }

    deinit { writes.cancel() }

    var offset: Int64 { unread.withLock { held in held.offset - Int64(held.bytes.count) } }

    var isDeleted: Bool { unread.withLock { held in held.isDeleted } }

    var written: Duration { Result { () throws(Errno) in Duration(try descriptor.stat().st_mtim) }[case: \.success] ?? .zero }

    func next() -> Result<LogLine, FileError>? {
        unread.withLock { held in
            switch exchange(&held.hasFailed, with: false) {
            case true: return nil
            case false:
                do throws(Errno) { return try held.line(of: descriptor, maxLineBytes: maxLineBytes).map { bytes in .success(LogLine(file: held.file, bytes: bytes)) } } catch {
                    held.hasFailed = true
                    return .failure(.system(error, at: held.file.filePath))
                }
            }
        }
    }
}

private struct FollowedFiles: Sendable {
    let maxLineBytes: Int
    let openFiles: Int
    let wrote: AsyncStream<Void>.Continuation
    var offsets: [Stat.Identity: Int64]
    private(set) var files: [FollowedFile] = []
    private(set) var failures: [FileError] = []

    mutating func open(_ changed: Result<[URL], FileError>) async {
        files.forEach { file in offsets[file.identity] = file.isDeleted ? nil : file.offset }
        let followed = files.filter { file in !file.isDeleted }
        let existing = Set(followed.map(\.identity))
        let candidates = (changed[case: \.success] ?? []).map { url in (url: url, status: Result { () throws(FileError) in try url.status(followingLinks: false) }) }
        let pending = candidates.compactMap { candidate -> (url: URL, identity: Stat.Identity)? in
            switch candidate.status {
            case .success(let stat?) where stat.type == .regular && !existing.contains(stat.identity): (candidate.url, stat.identity)
            case .success, .failure: nil
            }
        }.uniqued(on: \.identity)
        let room = openFiles - pending.count
        let newest = followed.count > room ? followed.map { file in (file: file, at: file.written) }.max(count: room) { first, second in first.at < second.at }.map(\.file) : followed
        let retained = Set(newest.map(\.identity))
        await files.filter { file in !retained.contains(file.identity) }.async.forEach { file in await file.end() }
        let opened = pending.compactMap { [offsets, maxLineBytes, wrote] candidate in
            Result { () throws(FileError) in
                try FileError.ifPresent(candidate.url) { try FollowedFile(candidate, offset: offsets[candidate.identity] ?? 0, maxLineBytes: maxLineBytes, wrote: wrote) }.flatMap(\.self)
            }.present()
        }
        files = newest + opened.compactMap { file in file[case: \.success] }
        let refused = candidates.compactMap { candidate -> FileError? in
            switch candidate.status {
            case .failure(let error): error
            case .success: nil
            }
        }
        failures = [changed[case: \.failure]].compactMap(\.self) + refused + opened.compactMap { file in file[case: \.failure] }
    }
}

extension LogLine.Folder {
    fileprivate func files(reading keys: Set<URLResourceKey>) -> (files: [(url: URL, values: URLResourceValues)], failures: [FileError]) {
        switch Self.present(url, url.canonical) {
        case .failure(let error): return ([], [error])
        case .success(nil): return ([], [])
        case .success(let directory?):
            let keys = keys.union([.isRegularFileKey])
            var refused: [(url: URL, error: any Error)] = []
            let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) { url, error in
                refused.append((url, error))
                return true
            }
            let listed = matching(entries?.compactMap { entry in entry as? URL } ?? []).map { file in (url: file, read: Self.present(file) { try file.resourceValues(forKeys: keys) }) }
            let unread = refused.map { url, error in Self.present(url) { () throws(any Error) -> URLResourceValues in throw error } }
            return (
                listed.compactMap { file in file.read[case: \.success]?.flatMap { values in values.isRegularFile == true ? (file.url, values) : nil } },
                chain(unread, listed.lazy.map(\.read)).compactMap { read in read[case: \.failure] }
            )
        }
    }

    private static func present<Value>(_ file: URL, _ read: () throws(any Error) -> Value) -> Result<Value?, FileError> { Result { () throws(FileError) in try FileError.ifPresent(file, read) } }

    fileprivate func changed(by change: Result<FileEvent.Batch, FileError>?, atOnce count: Int) -> [Result<[URL], FileError>] {
        let (changed, failures): ([URL], [FileError]) =
            switch change {
            case nil: ([], [])
            case .failure(let failure)?: ([], [failure])
            case .success(let batch)? where !batch.needsRescan: (matching(Array(batch.events.lazy.filter { event in event.flags.contains(.itemIsFile) }.map(\.url).uniqued())), [])
            case .success?: { listed in (listed.files.map(\.url), listed.failures) }(files(reading: []))
            }
        return [.success([])] + failures.map(Result.failure) + changed.chunks(ofCount: count).map { files in .success(Array(files)) }
    }

    fileprivate func matching(_ files: [URL]) -> [URL] {
        glob.map { glob in
            let volume = Result { try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]) }[case: \.success]
            let options = volume?.volumeSupportsCaseSensitiveNames == false ? FNM_CASEFOLD : 0
            return files.filter { file in unsafe fnmatch(glob, file.lastPathComponent, options) == 0 }
        } ?? files
    }
}

extension LogLine {

    // --- [HISTORY]

    public static func newest(
        in folders: [Folder], since earliest: Date = .distantPast, limit: Int, maxLineBytes: Int = Configuration.outputByteLimit, where matches: (Self) -> Bool = { _ in true }
    ) -> (lines: [Self], failures: [FileError]) {
        let (limit, listings) = (max(limit, 0), folders.map { folder in folder.files(reading: [.contentModificationDateKey]) })
        let files = listings.flatMap(\.files).map { file in (url: file.url, modified: file.values.contentModificationDate ?? .distantPast) }.sorted { first, second in first.modified > second.modified
        }
        let initial: (found: [(line: Self, at: Date)], failures: [FileError]) = ([], listings.flatMap(\.failures))
        let read = files.reduce(into: initial) { held, file in
            let floor = held.found.count < limit ? earliest : held.found.last?.at ?? .distantFuture
            do throws(FileError) {
                let lines = file.modified < floor ? [] : try newest(limit, in: file.url, since: floor, maxLineBytes: max(1, maxLineBytes), where: matches)
                held.found = chain(held.found, lines).min(count: limit) { first, second in first.at > second.at }
            } catch { held.failures.append(error) }
        }
        return (read.found.map(\.line), read.failures)
    }

    private static func newest(_ limit: Int, in file: URL, since earliest: Date, maxLineBytes: Int, where matches: (Self) -> Bool) throws(FileError) -> [(line: Self, at: Date)] {
        try FileError.ifPresent(file) { () throws(any Error) -> [(line: Self, at: Date)] in
            let owner = OwnedFileDescriptor(try FileDescriptor.open(file.localPath, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec]))
            let stat = try owner.descriptor.stat()
            let modified = Date(timeIntervalSince1970: Duration(stat.st_mtim) / .seconds(1))
            let lines: LinesFromEnd
            switch stat.type {
            case .regular where modified >= earliest: lines = LinesFromEnd(of: owner.descriptor, stat: stat, maxLineBytes: maxLineBytes)
            default: return []
            }
            let found = withoutActuallyEscaping(matches) { matches in
                Array(
                    lines.lazy.filter { bytes in !bytes.isEmpty }.map { bytes in (bytes: bytes, at: timestamp(of: bytes) ?? modified) }.prefix { line in line.at >= earliest }.map { line in
                        (line: Self(file: file, bytes: line.bytes), at: line.at)
                    }.filter { entry in matches(entry.line) }.prefix(limit))
            }
            return switch lines.failure {
            case nil: found
            case let failure?: throw failure
            }
        } ?? []
    }

    // --- [STREAM]

    public static func follow(in folder: Folder, maxLineBytes: Int = Configuration.outputByteLimit, openFiles: Int = 64) -> some AsyncSequence<Result<Self, FileError>, Never> & Sendable {
        let known = folder.files(reading: []).files.compactMap { file in Result { () throws(Errno) in try file.url.filePath.stat() }[case: \.success].map { stat in (stat.identity, stat.size) } }
        let (writes, wrote) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let count = max(1, openFiles)
        let initial = FollowedFiles(maxLineBytes: max(1, maxLineBytes), openFiles: count, wrote: wrote, offsets: Dictionary(known, uniquingKeysWith: max))
        let changes = merge(FileEvent.events(of: [folder.url]).results().map(Optional.some), writes.map { _ in nil })
        let held = changes.flatMap { change in folder.changed(by: change, atOnce: count).async }.reductions(into: initial) { held, changed in await held.open(changed) }
        let lines = held.flatMap { held in chain(held.failures.map(Result.failure).async, held.files.async.flatMap(\.async)) }
        return lines.filter { line in line[case: \.success]?.text.isEmpty != true }
    }
}
