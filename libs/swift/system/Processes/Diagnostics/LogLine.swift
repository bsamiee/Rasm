internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Darwin
internal import Encoding
public import Files
public import Foundation
internal import MemberwiseInit
public import Subprocess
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

    private static func timestamp(of bytes: Data) -> Date? { Result { try decoder.decode(Record.self, from: bytes) }.success?.timestamp }

}

extension FileDescriptor {
    fileprivate func readBlock(available: Int64, preferred: Int, buffered: Int, limit: Int, offset: (Int64) -> Int64) throws(Errno) -> (bytes: Data, requested: Int)? {
        let length = min(available, Int64(limit - buffered), Int64(max(1, preferred, buffered)))
        return length > 0 ? (try readData(fromAbsoluteOffset: offset(length), length: Int(length)), Int(length)) : nil
    }
}

extension LogLine {

    // --- [HISTORY]

    public static func newest(
        in folders: [Folder], since earliest: Date = .distantPast, limit: Int, maxLineBytes: Int = Configuration.outputByteLimit, where matches: (Self) -> Bool = { _ in true }
    ) -> (lines: [Self], failures: [FileError]) {
        let listings = folders.map { folder in folder.files() }
        let files = limit > 0 ? listings.flatMap(\.files).sorted { first, second in first.stat.modified > second.stat.modified } : []
        let newestFirst = { (first: (line: Self, at: Date), second: (line: Self, at: Date)) in first.at > second.at }
        var failures = listings.flatMap(\.failures)
        var found: [(line: Self, at: Date)] = []
        var floor: Date { found.count < limit ? earliest : found.last?.at ?? earliest }
        files.lazy.prefix { file in file.stat.modificationDate >= floor }.forEach { file in
            do throws(FileError) {
                let lines = try newest(limit, in: file.url, since: floor, maxLineBytes: max(1, maxLineBytes), where: matches)
                switch lines.count {
                case 0: break
                case ..<(limit - found.count): found += lines
                default: found = chain(found, lines).min(count: limit, sortedBy: newestFirst)
                }
            } catch { failures.append(error) }
        }
        let ordered = found.count < limit ? found.sorted(by: newestFirst) : found
        return (ordered.map(\.line), failures)
    }

    private static func newest(_ limit: Int, in file: URL, since earliest: Date, maxLineBytes: Int, where matches: (Self) -> Bool) throws(FileError) -> [(line: Self, at: Date)] {
        try FileError.ifPresent(file) { () throws(any Error) -> [(line: Self, at: Date)] in
            let owner = OwnedFileDescriptor(try FileDescriptor.open(file.localPath, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec]))
            defer { extendLifetime(owner) }
            let stat = try owner.descriptor.stat()
            let modified = stat.modificationDate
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

    public static func follow<Value, Failure: Error>(
        in folder: Folder, maxLineBytes: Int = Configuration.outputByteLimit, openFiles: Int = 64, _ body: (any AsyncSequence<Result<Self, FileError>, Never> & Sendable) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        switch FilePath(folder.url) {
        case nil: return try await body([Result<Self, FileError>.failure(.invalidPath(folder.url))].async)
        case .some: break
        }
        let baseline = folder.files()
        let watcher = FileEvent.events(of: [folder.url])
        let changes = AsyncChannel<FollowedFiles.Change>()
        let lines = AsyncChannel<Result<LogLine, FileError>>()
        let ready = Deferred<Void, Never>()
        let outcome = await withDiscardingTaskGroup { group in
            group.addTask {
                defer { changes.finish() }
                await watcher.results().forEach { batch in await changes.send(.directory(batch)) }
            }
            group.addTask {
                let offsets = Dictionary(baseline.files.map { file in (file.stat.identity, file.stat.size) }, uniquingKeysWith: max)
                var files = FollowedFiles(folder: folder, maxLineBytes: max(1, maxLineBytes), openFiles: max(1, openFiles), changes: changes, lines: lines, offsets: offsets, ready: ready)
                await files.follow(baseline.failures)
            }
            defer {
                group.cancelAll()
                changes.finish()
                lines.finish()
                watcher.cancel()
            }
            _ = await ready.wait()
            return await Result { () async throws(Failure) in try await body(lines) }
        }
        return try outcome.get()
    }
}

extension LogLine.Folder {
    fileprivate func files(among paths: [URL]? = nil) -> (files: [(url: URL, stat: Stat)], failures: [FileError]) {
        let volume = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let options = volume?.volumeSupportsCaseSensitiveNames == false ? FNM_CASEFOLD : 0
        let entries = url.entries(descending: true, among: paths) { file in glob.map { glob in unsafe fnmatch(glob, file.lastPathComponent, options) == 0 } ?? true }
        let found = entries.compactMap { file, status in status.success.flatMap(\.self).map { stat in (url: file, stat: stat) } }
        return (found.filter { file in file.stat.type == .regular }, entries.compactMap { _, status in status.failure })
    }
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
        var newline = held.lastIndex(of: LogLine.newline)
        do throws(Errno) {
            while newline == nil, let (bytes, length) = try descriptor.readBlock(available: start, preferred: blockSize, buffered: held.count, limit: maxLineBytes, offset: { start - $0 }) {
                try Errno.require(bytes.count == length, .ioError)
                held = bytes + held
                start -= Int64(length)
                newline = bytes.lastIndex(of: LogLine.newline)
            }
        } catch {
            (start, held, failure) = (0, Data(), error)
            return nil
        }
        switch newline {
        case let newline?:
            let line = held[held.index(after: newline)...]
            held = held[..<newline]
            return line
        case nil: return held.isEmpty ? nil : exchange(&held, with: Data())
        }
    }
}

private final class FollowedFile {
    private let descriptor: FileDescriptor
    private let end: @Sendable () async -> Void
    private let writes: Task<Void, Never>
    private var position: Int64
    private var partial = Data()
    private(set) var url: URL
    private(set) var stat: Stat

    init?(_ candidate: (url: URL, stat: Stat), offset: Int64, changes: AsyncChannel<FollowedFiles.Change>) throws(any Error) {
        let owner = OwnedFileDescriptor(try FileDescriptor.open(candidate.url.localPath, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec]))
        let opened = try owner.descriptor.stat()
        switch opened.type {
        case .regular where opened.identity == candidate.stat.identity:
            (descriptor, position, url, stat) = (owner.descriptor, offset, candidate.url, opened)
            let watch = owner.watch([.written, .extended, .renamed, .deleted])
            end = watch.end
            writes = Task { [identity = opened.identity] in await watch.changes.forEach { events in await changes.send(.file(identity, events)) } }
        default: return nil
        }
    }

    var offset: Int64 { position - Int64(partial.count) }

    func drain(limit: Int, events: FileDescriptor.Changes, _ send: (LogLine) async -> Void) async throws(Errno) {
        stat = try descriptor.stat()
        url = events.contains(.renamed) ? (try? descriptor.path().url) ?? url : url
        (position, partial) = stat.size < position ? (0, Data()) : (position, partial)
        var remaining = stat.size - position
        while !Task.isCancelled, let (bytes, _) = try descriptor.readBlock(available: remaining, preferred: stat.preferredIOBlockSize, buffered: partial.count, limit: limit, offset: { _ in position })
        {
            switch bytes.count {
            case 0:
                stat = try descriptor.stat()
                try Errno.require(stat.size <= position, .ioError)
                remaining = stat.size < position ? min(remaining, stat.size) : 0
                (position, partial) = stat.size < position ? (0, Data()) : (position, partial)
                continue
            default: remaining -= Int64(bytes.count)
            }
            position += Int64(bytes.count)
            var pieces = bytes.split(separator: LogLine.newline, omittingEmptySubsequences: false)
            pieces[0] = partial + pieces[0]
            partial = pieces[pieces.count - 1].count < limit ? pieces.removeLast() : Data()
            await pieces.lazy.filter { !$0.isEmpty }.async.prefix { _ in !Task.isCancelled }.forEach { bytes in await send(LogLine(file: url, bytes: bytes)) }
        }
    }

    func close() async {
        await withTaskCancellationShield {
            writes.cancel()
            await end()
            await writes.value
        }
    }
}

private struct FollowedFiles {
    enum Change: Sendable {
        case directory(Result<FileEvent.Batch, FileError>)
        case file(Stat.Identity, FileDescriptor.Changes)
    }

    let folder: LogLine.Folder
    let maxLineBytes: Int
    let openFiles: Int
    let changes: AsyncChannel<Change>
    let lines: AsyncChannel<Result<LogLine, FileError>>
    var offsets: [Stat.Identity: Int64]
    var ready: Deferred<Void, Never>?
    var files: [Stat.Identity: FollowedFile] = [:]

    private mutating func send(_ line: Result<LogLine, FileError>) async {
        ready.take()?.resolve()
        await lines.send(line)
    }

    mutating func follow(_ failures: [FileError]) async {
        defer { ready?.resolve() }
        await failures.async.forEach { failure in await send(.failure(failure)) }
        await changes.forEach { change in
            switch change {
            case .directory(.failure(let failure)): await send(.failure(failure))
            case .directory(.success(let batch)):
                await reconcile(with: batch)
                ready.take()?.resolve()
            case .file(let identity, let events): await drain(identity, events: events)
            }
        }
        await withTaskCancellationShield { await files.keys.async.forEach { identity in await retire(identity) } }
        lines.finish()
    }

    private mutating func reconcile(with batch: FileEvent.Batch) async {
        let isFull = batch.needsRescan || !batch.events.allSatisfy { event in event.flags.contains(.itemIsFile) }
        let listing = folder.files(among: isFull ? nil : Array(batch.events.lazy.map(\.url).uniqued()))
        await listing.failures.async.forEach { failure in await send(.failure(failure)) }
        let moved = batch.needsRescan || batch.events.contains { event in event.flags.contains(.itemRenamed) }
        await files.keys.async.forEach { identity in await drain(identity, events: moved ? .renamed : []) }

        let held = files.values.map { file in (url: file.url, stat: file.stat) }
        let arrived = listing.files.filter { file in files[file.stat.identity] == nil }.uniqued(on: \.stat.identity)
        let newest = (held + arrived).max(count: openFiles) { first, second in first.stat.modified < second.stat.modified }
        let identities = newest.map(\.stat.identity)
        let kept = Set(identities)
        let passing = arrived.filter { file in !kept.contains(file.stat.identity) && offsets[file.stat.identity] != file.stat.size }
        let room = openFiles - (passing.isEmpty ? 0 : 1)
        let staying = Set(identities.filter { identity in files[identity] != nil }.suffix(room))
        await files.keys.filter { identity in !staying.contains(identity) }.async.forEach { identity in await retire(identity) }
        await passing.async.forEach { file in
            let opened = await open(file)
            await retire(opened)
        }
        await newest.filter { file in !staying.contains(file.stat.identity) }.async.forEach { file in _ = await open(file) }
        let listed = Set(listing.files.map(\.stat.identity))
        offsets = isFull && listing.failures.isEmpty ? offsets.filter { identity, _ in listed.contains(identity) || files[identity] != nil } : offsets
    }

    private mutating func open(_ candidate: (url: URL, stat: Stat)) async -> Stat.Identity? {
        func follow(_ stat: Stat) throws(any Error) -> FollowedFile? {
            try stat.type == .regular && files[stat.identity] == nil && !Task.isCancelled ? FollowedFile((candidate.url, stat), offset: offsets[stat.identity] ?? 0, changes: changes) : nil
        }
        do throws(FileError) {
            let opened = try FileError.ifPresent(candidate.url) { try follow(candidate.stat) ?? candidate.url.status(followingLinks: false).flatMap(follow) }
            switch opened.flatMap(\.self) {
            case nil: return nil
            case let file?:
                let identity = file.stat.identity
                files[identity] = file
                await drain(identity)
                return identity
            }
        } catch {
            await send(.failure(error))
            return nil
        }
    }

    private mutating func drain(_ identity: Stat.Identity, events: FileDescriptor.Changes = []) async {
        switch files[identity] {
        case nil: ()
        case let file?:
            let failure = await Errno.failure { () async throws(Errno) in try await file.drain(limit: maxLineBytes, events: events) { line in await send(.success(line)) } }
            switch (failure, file.stat.linkCount) {
            case (nil, 1...): offsets[identity] = file.offset
            case (nil, _): await retire(identity)
            case (let failure?, _):
                await retire(identity)
                await send(.failure(.system(failure, at: FilePath(file.url))))
            }
        }
    }

    private mutating func retire(_ identity: Stat.Identity?) async {
        switch identity.flatMap({ key in files.removeValue(forKey: key) }) {
        case nil: ()
        case let file?:
            offsets[file.stat.identity] = file.stat.linkCount == 0 ? nil : file.offset
            await file.close()
        }
    }
}
