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

    private enum CodingKeys: CodingKey { case file, text }
    private struct Record: Decodable { let timestamp: Date? }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601)
    fileprivate static let newline = UInt8(ascii: "\n")

    public let file: URL
    public let text: String
    public let timestamp: Date?

    init(file: URL, bytes: Data) {
        self.file = file
        text = String(decoding: bytes, as: UTF8.self)
        timestamp = text.unicodeScalars.first { !$0.properties.isWhitespace && $0 != "\u{FEFF}" } == "{" ? Result { try Self.decoder.decode(Record.self, from: bytes) }.success?.timestamp : nil
    }
}

extension FilePath {
    fileprivate func openLog() throws(Errno) -> FileDescriptor { try FileDescriptor.open(self, relativeTo: .workingDirectory, .readOnly, options: [.nonBlocking, .noFollow, .closeOnExec]) }
}

// --- [HISTORY] -------------------------------------------------------------------------

extension LogLine {
    public static func newest(
        in folders: [Folder], since earliest: Date = .distantPast, limit: Int, maxLineBytes: Int = Configuration.outputByteLimit, where matches: (Self) -> Bool = { _ in true }
    ) -> (lines: [Self], failures: [FileError]) {
        let listings = limit > 0 ? Array(folders.lazy.prefix { _ in !Task.isCancelled }.map { $0.files() }) : []
        let files = listings.flatMap(\.files).sorted { first, second in first.stat.modified > second.stat.modified }
        let newestFirst = { (first: (line: Self, at: Date), second: (line: Self, at: Date)) in first.at > second.at }
        var found: [(line: Self, at: Date)] = []
        var floor: Date { found.count < limit ? earliest : found.last?.at ?? earliest }
        let candidates = files.lazy.prefix { !Task.isCancelled && $0.stat.modificationDate >= floor }
        let unreadable: [FileError] = candidates.compactMap { file in
            FileError.failure { () throws(FileError) in
                let lines = try newest(limit, in: file.url, since: floor, maxLineBytes: max(1, maxLineBytes), where: matches)
                switch lines.count {
                case 0: return
                case ..<(limit - found.count): found.append(contentsOf: lines)
                default: found = chain(found, lines).min(count: limit, sortedBy: newestFirst)
                }
            }
        }
        let failures = listings.flatMap(\.failures) + unreadable
        let ordered = found.count < limit ? found.sorted(by: newestFirst) : found
        return (ordered.map(\.line), Task.isCancelled && limit > 0 ? failures + [.cancelled] : failures)
    }

    private static func newest(_ limit: Int, in file: URL, since earliest: Date, maxLineBytes: Int, where matches: (Self) -> Bool) throws(FileError) -> [(line: Self, at: Date)] {
        try FileError.ifPresent(file) {
            let descriptor = try file.localPath.openLog()
            return try descriptor.closeAfter { () throws(any Error) -> [(line: Self, at: Date)] in
                let stat = try descriptor.stat()
                let modified = stat.modificationDate
                var lines = FileLines(url: file, descriptor: descriptor, limit: maxLineBytes, stat: stat, position: stat.type == .regular && modified >= earliest ? stat.size : 0)
                var found: [(line: Self, at: Date)] = []
                while found.count < limit, let bytes = try lines.previous() {
                    let line = Self(file: file, bytes: bytes)
                    let date = line.timestamp ?? modified
                    switch date {
                    case ..<earliest: return found
                    case _ where matches(line): found.append((line, date))
                    default: continue
                    }
                }
                return found
            }
        } ?? []
    }
}

private struct FileLines {
    var url: URL
    let descriptor: FileDescriptor
    let limit: Int
    var stat: Stat
    var position: Int64
    var held = Data()

    var pending: Range<Int64> { (position - Int64(held.count))..<position }
    private var blockSize: Int { max(1, stat.preferredIOBlockSize) }

    mutating func previous() throws(Errno) -> Data? {
        var trailing: [Data] = []
        var remaining = limit
        while !Task.isCancelled, let block = try previousBlock() {
            let suffix = block.suffix(remaining)
            let newline = suffix.lastIndex(of: LogLine.newline)
            let piece = suffix[(newline.map { $0 + 1 } ?? suffix.startIndex)...]
            held = block[..<(newline ?? suffix.startIndex)]
            remaining -= piece.count
            switch newline {
            case nil where remaining > 0 && position > 0: trailing.append(piece)
            case .some where remaining == limit: continue
            case _ where trailing.isEmpty: return piece
            default:
                var line = Data(capacity: limit - remaining)
                line.append(piece)
                while !Task.isCancelled, let chunk = trailing.popLast() { line.append(chunk) }
                return Task.isCancelled ? nil : line
            }
        }
        return nil
    }

    private mutating func previousBlock() throws(Errno) -> Data? {
        switch held.count {
        case 0 where position == 0: return nil
        case 0:
            let length = min(Int(position), blockSize)
            position -= Int64(length)
            let block = try descriptor.readData(fromAbsoluteOffset: position, length: length)
            try Errno.require(block.count == length, .ioError)
            return block
        default: return held
        }
    }

    mutating func drain(events: FileDescriptor.Changes, _ send: (LogLine) async -> Void) async throws(Errno) {
        try refresh()
        url = try events.contains(.renamed) && stat.linkCount > 0 ? FileError.ifPresent { () throws(Errno) in try descriptor.path().url } ?? url : url
        while !Task.isCancelled, position < stat.size {
            var block = try descriptor.readData(fromAbsoluteOffset: position, length: min(blockSize, Int(stat.size - position)))
            switch block.count {
            case 0:
                let end = position
                try refresh()
                try Errno.require(stat.size <= end, .ioError)
            default: position += Int64(block.count)
            }
            while !Task.isCancelled, !block.isEmpty {
                let prefix = block.prefix(limit - held.count)
                let newline = prefix.firstIndex(of: LogLine.newline)
                let piece = prefix[..<(newline ?? prefix.endIndex)]
                block = block[(newline.map { $0 + 1 } ?? prefix.endIndex)...]
                switch held.count + piece.count {
                case 0: continue
                case ..<limit where newline == nil: held.append(piece)
                case _ where held.isEmpty: await send(LogLine(file: url, bytes: piece))
                default:
                    held.append(piece)
                    await send(LogLine(file: url, bytes: exchange(&held, with: Data())))
                }
            }
        }
    }

    private mutating func refresh() throws(Errno) {
        stat = try descriptor.stat()
        (position, held) = stat.size < position ? (0, Data()) : (position, held)
    }
}

// --- [STREAM] --------------------------------------------------------------------------

extension LogLine {
    public static func follow<Value, Failure: Error>(
        in folder: Folder, maxLineBytes: Int = Configuration.outputByteLimit, openFiles: Int = 64, _ body: (any AsyncSequence<Result<Self, FileError>, Never> & Sendable) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        switch FilePath(folder.url) {
        case nil: return try await body([Result<Self, FileError>.failure(.invalidPath(folder.url))].async)
        case .some: break
        }
        let (existing, failures) = folder.files()
        let offsets = Dictionary(existing.lazy.map { ($0.stat.identity, $0.stat.size..<$0.stat.size) }) { first, second in first.upperBound > second.upperBound ? first : second }
        let watcher = FileEvent.events(of: [folder.url])
        let changes = AsyncChannel<FollowedFiles.Change>()
        let lines = AsyncChannel<Result<LogLine, FileError>>()
        let ready = Deferred<Void, Never>()
        let outcome = await withDiscardingTaskGroup { group in
            group.addTask {
                defer { changes.finish() }
                var batches = watcher.results().makeAsyncIterator()
                while let batch = await batches.next(isolation: #isolation) { await changes.send(.directory(batch)) }
            }
            group.addTask {
                var files = FollowedFiles(folder: folder, maxLineBytes: max(1, maxLineBytes), openFiles: max(1, openFiles), changes: changes, lines: lines, offsets: offsets, ready: ready)
                await files.follow(failures)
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
        do throws(FileError) {
            let sensitive =
                try glob == nil
                ? nil
                : FileError.ifPresent(url) {
                    let path = try url.localPath
                    return try fileCall(retryingInterrupts: true) { unsafe path.withPlatformString { name in unsafe pathconf(name, _PC_CASE_SENSITIVE) } }
                }
            let options = sensitive == 0 ? FNM_CASEFOLD : 0
            let entries = url.entries(descending: true, among: paths) { file in !Task.isCancelled && (glob.map { glob in unsafe fnmatch(glob, file.lastPathComponent, options) == 0 } ?? true) }
            let found = entries.compactMap { file, status -> (url: URL, stat: Stat)? in
                switch status {
                case .success(let stat?) where stat.type == .regular: (url: file, stat: stat)
                default: nil
                }
            }
            return (found, entries.compactMap { _, status in status.failure })
        } catch { return ([], [error]) }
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
    var offsets: [Stat.Identity: Range<Int64>]
    var ready: Deferred<Void, Never>?
    var files: [Stat.Identity: (lines: FileLines, close: @Sendable () async -> Void)] = [:]

    private mutating func send(_ line: Result<LogLine, FileError>) async {
        ready.take()?.resolve()
        await lines.send(line)
    }

    mutating func follow(_ failures: [FileError]) async {
        await report(failures)
        var updates = changes.makeAsyncIterator()
        while let change = await updates.next() {
            switch change {
            case .directory(.failure(let failure)): await send(.failure(failure))
            case .directory(.success(let batch)):
                await reconcile(with: batch)
                ready.take()?.resolve()
            case .file(let identity, let events): await drain(identity, events: events)
            }
        }
        ready?.resolve()
        lines.finish()
        while let file = files.popFirst()?.value { await file.close() }
    }

    private mutating func report(_ failures: [FileError]) async {
        var errors = failures.makeIterator()
        while !Task.isCancelled, let error = errors.next() { await send(.failure(error)) }
    }

    private mutating func reconcile(with batch: FileEvent.Batch) async {
        let full = batch.needsRescan || !batch.events.allSatisfy { $0.flags.contains(.itemIsFile) }
        let listing = folder.files(among: full ? nil : Array(batch.events.lazy.map(\.url).uniqued()))
        await report(listing.failures)
        let listed = Set(listing.files.map(\.stat.identity))
        let moved = full || batch.events.contains { $0.flags.contains(.itemRenamed) }
        let changed = moved || !listing.failures.isEmpty || batch.events.contains { !$0.flags.isDisjoint(with: [.itemRemoved, .itemCreated]) } || listed.contains { files[$0] == nil }
        var active = changed ? Array(files.keys) : Array(listed)
        while !Task.isCancelled, let identity = active.popLast() { await drain(identity, events: moved ? .renamed : []) }

        let held = files.values.map { (url: $0.lines.url, stat: $0.lines.stat) }
        let arrived = listing.files.filter { files[$0.stat.identity] == nil }.uniqued(on: \.stat.identity)
        let newest = (held + arrived).max(count: openFiles) { first, second in first.stat.modified < second.stat.modified }
        let identities = newest.map(\.stat.identity)
        let kept = Set(identities)
        let passing = arrived.filter { !kept.contains($0.stat.identity) && offsets[$0.stat.identity]?.upperBound != $0.stat.size }
        let staying = Set(identities.filter { files[$0] != nil }.suffix(openFiles - (passing.isEmpty ? 0 : 1)))
        var evicted = files.keys.filter { !staying.contains($0) }
        while let identity = evicted.popLast() { await files.removeValue(forKey: identity)?.close() }
        var reads = chain(passing, newest.filter { files[$0.stat.identity] == nil }).makeIterator()
        while !Task.isCancelled, let file = reads.next() { await open(file.url, keeping: kept.contains(file.stat.identity)) }
        offsets = full && listing.failures.isEmpty ? offsets.filter { identity, _ in listed.contains(identity) || files[identity] != nil } : offsets
    }

    private mutating func open(_ url: URL, keeping: Bool) async {
        do {
            let descriptor: FileDescriptor
            switch try FileError.ifPresent(url, { try url.localPath.openLog() }) {
            case nil: return
            case let opened?: descriptor = opened
            }
            let owner = OwnedFileDescriptor(descriptor)
            let stat = try descriptor.stat()
            let identity = stat.identity
            let saved = offsets[identity] ?? 0..<0
            let reader = FileLines(url: url, descriptor: descriptor, limit: maxLineBytes, stat: stat, position: stat.size < saved.upperBound ? 0 : saved.lowerBound)
            let current = stat.type == .regular && files[identity] == nil ? await read(reader) : nil
            switch current {
            case let current? where keeping && !Task.isCancelled:
                let watch = owner.watch([.written, .extended, .renamed, .deleted, .revoked])
                let writes = Task { [changes] in
                    var events = watch.changes.makeAsyncIterator()
                    while let event = await events.next() { await changes.send(.file(identity, event)) }
                }
                files[identity] = (
                    current,
                    {
                        await withTaskCancellationShield {
                            writes.cancel()
                            await watch.end()
                            await writes.value
                        }
                    }
                )
            default: try owner.close()
            }
        } catch let error as Errno { await send(.failure(.system(error, at: FilePath(url)))) } catch { await send(.failure(FileError(error))) }
    }

    private mutating func drain(_ identity: Stat.Identity, events: FileDescriptor.Changes) async {
        switch files.removeValue(forKey: identity) {
        case nil: return
        case (let reader, let close)?:
            switch await read(reader, events: events) {
            case nil: await close()
            case let current?: files[identity] = (current, close)
            }
        }
    }

    private mutating func read(_ reader: consuming FileLines, events: FileDescriptor.Changes = []) async -> FileLines? {
        var file = consume reader
        defer { offsets[file.stat.identity] = file.stat.linkCount == 0 ? nil : file.pending }
        do throws(Errno) {
            try await file.drain(events: events) { line in await send(.success(line)) }
            return file.stat.linkCount > 0 ? file : nil
        } catch {
            await send(.failure(.system(error, at: FilePath(file.url))))
            return nil
        }
    }
}
