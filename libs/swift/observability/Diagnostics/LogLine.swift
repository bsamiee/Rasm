internal import AsyncAlgorithms
internal import CasePathsCore
internal import Darwin
internal import Dispatch
internal import Encoding
package import Errors
internal import Files
package import Foundation
internal import Synchronization
internal import System

// --- [MODELS] --------------------------------------------------------------------------

package struct LogLine: Encodable, Sendable {
    package struct Folder: Codable, Hashable, Sendable {
        package let url: URL
        package let glob: String?

        package init(url: URL, glob: String? = nil) { (self.url, self.glob) = (url, glob) }

        func match(_ files: [URL]) throws(DomainError<DiagnosticReason>) -> [URL] {
            guard let glob else { return files }
            let folded: Bool
            do {
                folded =
                    try url.ifPresent {
                        try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false
                    } == true
            } catch {
                throw DomainError<DiagnosticReason>(subject: url.path(percentEncoded: false), error)
            }
            return files.filter { file in unsafe fnmatch(glob, file.lastPathComponent, folded ? FNM_CASEFOLD : 0) == 0 }
        }

        func files() throws(DomainError<DiagnosticReason>) -> [URL] {
            do {
                let paths = try url.ifPresent { try FileManager.default.subpathsOfDirectory(atPath: url.path(percentEncoded: false)).map { path in url.appending(path: path) } } ?? []
                return try match(paths)
            } catch {
                throw DomainError<DiagnosticReason>(subject: url.path(percentEncoded: false), error)
            }
        }
    }

    private struct Record: Decodable {
        let timestamp: Date
    }

    private final class SharedDescriptor: Sendable {
        private let state: Mutex<OwnedFileDescriptor?>

        init(_ descriptor: consuming OwnedFileDescriptor) { state = Mutex(.some(consume descriptor)) }

        func withDescriptor<Value>(_ body: (FileDescriptor) throws(Errno) -> Value) throws(Errno) -> Value {
            try state.withLock { held throws(Errno) in
                guard let descriptor = held?.descriptor else { throw .badFileDescriptor }
                return try body(descriptor)
            }
        }

        func close() throws(Errno) {
            let owned = state.withLock { held in held.take() }
            try owned?.close()
        }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in try Date(iso8601: decoder.singleValueContainer().decode(String.self)) }
        return decoder
    }()

    package let file: URL
    package let text: String

    init(file: URL, bytes: some Collection<UInt8>) { (self.file, text) = (file, String(decoding: bytes, as: UTF8.self)) }

    package var timestamp: Date? { Result { try Self.decoder.decode(Record.self, from: Data(text.utf8)) }[case: \.success]?.timestamp }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogLine {
    // --- [HISTORY]

    package static func newest(in folders: [Folder], since earliest: Date?, limit: Int, where matching: (Self) -> Bool) -> (lines: [Self], failures: [DomainError<DiagnosticReason>]) {
        let floor = earliest ?? .distantPast
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let listed: [Result<[URL], DomainError<DiagnosticReason>>] = folders.map { folder in Result { () throws(DomainError<DiagnosticReason>) in try folder.files() } }
        let files: [URL] = listed.flatMap { listing in listing[case: \.success] ?? [] }
        let read: [Result<[(line: Self, at: Date)], DomainError<DiagnosticReason>>] = files.map { file in
            do {
                return .success(try readNewest(in: file, keys: keys, floor: floor, limit: limit, where: matching))
            } catch {
                return .failure(DomainError<DiagnosticReason>(subject: file.path(percentEncoded: false), error))
            }
        }
        let ranked = read.flatMap { result in result[case: \.success] ?? [] }
        let failures = listed.compactMap { listing in listing[case: \.failure] } + read.compactMap { result in result[case: \.failure] }
        return (ranked.top(limit: limit, by: \.at).map(\.line), failures)
    }

    private static func readNewest(in file: URL, keys: Set<URLResourceKey>, floor: Date, limit: Int, where matching: (Self) -> Bool) throws -> [(line: Self, at: Date)] {
        guard limit > 0,
            let values = try file.ifPresent({ try file.resourceValues(forKeys: keys) }),
            values.isRegularFile == true,
            let modified = values.contentModificationDate,
            modified >= floor,
            let descriptor = try file.ifPresent({ try FileDescriptor.open(file.filePath, .readOnly, options: .closeOnExec) })
        else { return [] }
        return try descriptor.closing {
            let stat = try descriptor.stat()
            let bufferSize = max(Int(stat.preferredIOBlockSize), 4096)
            let newline = UInt8(ascii: "\n")
            let chunks = sequence(state: (end: stat.size, carried: [Data]())) { state -> Result<Data, Errno>? in
                guard state.end > 0 else { return nil }
                let start = max(state.end - Int64(bufferSize), 0)
                do throws(Errno) {
                    let read = try descriptor.readData(fromAbsoluteOffset: start, length: Int(state.end - start))
                    state.end = start
                    let split = start > 0 ? read.firstIndex(of: newline) : nil
                    guard start == 0 || split != nil else {
                        state.carried.append(read)
                        return .success(Data())
                    }
                    let head = split.map { read.index(after: $0) } ?? read.startIndex
                    let complete = state.carried.reversed().reduce(into: Data(read[head...])) { bytes, fragment in bytes.append(fragment) }
                    state.carried = split.map { [Data(read[..<$0])] } ?? []
                    return .success(complete)
                } catch {
                    state.end = 0
                    return .failure(error)
                }
            }
            var found: [(line: Self, at: Date)] = []
            for read in chunks {
                let chunk = try read.get()
                let ranges = sequence(state: chunk.endIndex) { cursor -> Range<Int>? in
                    guard cursor > chunk.startIndex else { return nil }
                    let end = cursor
                    let previous = chunk[..<end].lastIndex(of: newline)
                    let start = previous.map { chunk.index(after: $0) } ?? chunk.startIndex
                    cursor = previous ?? chunk.startIndex
                    return start..<end
                }
                for range in ranges where !range.isEmpty {
                    let line = Self(file: file, bytes: chunk[range])
                    let at = line.timestamp ?? modified
                    guard at >= floor else { return found }
                    guard matching(line) else { continue }
                    found.append((line, at))
                    guard found.count < limit else { return found }
                }
            }
            return found
        }
    }

    // --- [STREAM]

    package static func follow(in folder: Folder) -> some AsyncSequence<(lines: [Self], failures: [DomainError<DiagnosticReason>]), Never> & Sendable {
        let keys: Set<URLResourceKey> = [.fileIdentifierKey, .fileSizeKey]
        let baseline = Result { () throws(DomainError<DiagnosticReason>) in
            try folder.files().map { file throws(DomainError<DiagnosticReason>) in
                do {
                    return try file.ifPresent { try file.resourceValues(forKeys: keys) }
                } catch {
                    throw DomainError<DiagnosticReason>(subject: file.path(percentEncoded: false), error)
                }
            }
        }
        let sizes = Dictionary(
            (baseline[case: \.success] ?? []).compactMap { values -> (Inode, Int64)? in
                guard let inode = values?.fileIdentifier, let size = values?.fileSize else { return nil }
                return (Inode(inode), Int64(size))
            },
            uniquingKeysWith: max,
        )
        let (batches, delivery) = AsyncStream<(lines: [Self], failures: [DomainError<DiagnosticReason>])>.makeStream()
        let initial: (followed: Set<Inode>, found: [(file: URL, descriptor: SharedDescriptor, from: Int64)]) = ([], [])
        let found = FileEvent.events(of: [folder.url]).reductions(into: initial) { held, batch in
            let listed = Result { () throws(DomainError<DiagnosticReason>) -> [URL] in
                let delivery =
                    switch batch {
                        case .success(let events): events
                        case .failure(let error): throw DomainError<DiagnosticReason>(subject: error.subject, reason: .file(error))
                    }
                guard case .events(let events, _) = delivery, !events.contains(where: \.mustScanSubDirs) else { return try folder.files() }
                do {
                    guard let root = try folder.url.ifPresent({ try folder.url.canonical().filePath }) else { return [] }
                    let paths = Set(
                        events.compactMap { event -> FilePath? in
                            let path = event.url.filePath
                            return path.starts(with: root) && event.inode.map { inode in held.followed.contains(inode) } != true
                                ? FilePath(root: nil, path.components.dropFirst(root.components.count)) : nil
                        }
                    )
                    return try folder.match(paths.map { path in folder.url.appending(path: path.string) })
                } catch {
                    throw DomainError<DiagnosticReason>(subject: folder.url.path(percentEncoded: false), error)
                }
            }
            switch listed {
                case .failure(let failure):
                    held.found = []
                    delivery.yield(([], [failure]))
                case .success(let files):
                    let results: [Result<(file: URL, descriptor: SharedDescriptor, inode: Inode)?, DomainError<DiagnosticReason>>] = files.map { file in
                        do {
                            return .success(try openFollowable(file, followed: &held.followed))
                        } catch {
                            return .failure(DomainError<DiagnosticReason>(subject: file.path(percentEncoded: false), error))
                        }
                    }
                    held.found = results.compactMap { result in
                        switch result {
                            case .success(let entry?): (entry.file, entry.descriptor, sizes[entry.inode] ?? 0)
                            case .success(nil), .failure: nil
                        }
                    }
                    let failures = results.compactMap { result in
                        switch result {
                            case .failure(let error): error
                            case .success: nil
                        }
                    }
                    if !failures.isEmpty { delivery.yield(([], failures)) }
            }
        }
        delivery.yield(([], [baseline[case: \.failure]].compactMap(\.self)))
        let following = Task {
            await withDiscardingTaskGroup { group in
                for await (file, box, from) in found.flatMap(\.found.async) {
                    group.addTask { await follow(file, through: box, from: from, into: delivery) }
                }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        return batches
    }

    private static func openFollowable(_ file: URL, followed: inout Set<Inode>) throws -> (file: URL, descriptor: SharedDescriptor, inode: Inode)? {
        guard let descriptor = try file.ifPresent({ try FileDescriptor.open(file.filePath, .readOnly, options: [.nonBlocking, .closeOnExec]) }) else { return nil }
        let box = SharedDescriptor(OwnedFileDescriptor(descriptor))
        do throws(Errno) {
            let stat = try descriptor.stat()
            guard stat.type == .regular, followed.insert(stat.inode).inserted else {
                try box.close()
                return nil
            }
            return (file, box, stat.inode)
        } catch {
            return try AggregateError<any Error>.withCleanup({ throw error }, cleanup: box.close)
        }
    }

    private static func follow(
        _ file: URL,
        through box: SharedDescriptor,
        from offset: Int64,
        into delivery: AsyncStream<(lines: [Self], failures: [DomainError<DiagnosticReason>])>.Continuation,
    ) async {
        do throws(Errno) {
            let stream = try box.withDescriptor { descriptor throws(Errno) in
                try FileEvent.events(of: descriptor, eventMask: [.write, .extend, .rename, .delete])
            }
            let events = stream.map { flags in flags.map(DispatchSource.FileSystemEvent.init(rawValue:)) }.prefix { event in event?.contains(.delete) != true }
            let deleted: [DispatchSource.FileSystemEvent?] = [.delete]
            let initial: (file: URL, offset: Int64, lines: [Self], failures: [DomainError<DiagnosticReason>]) = (file, offset, [], [])
            let reads = chain(events, deleted.async)
                .reductions(into: initial) { held, event in
                    do {
                        let step: (file: URL, offset: Int64, lines: [Self]) = try box.withDescriptor { descriptor throws(Errno) in
                            let current = event?.contains(.rename) == true ? URL(filePath: try descriptor.path().string) : held.file
                            let stat = try descriptor.stat()
                            let start = held.offset <= stat.size ? held.offset : 0
                            let fresh = try descriptor.readData(fromAbsoluteOffset: start, length: Int(max(stat.size - start, 0)))
                            let cutoff = fresh.lastIndex(of: UInt8(ascii: "\n")).map { end in end + 1 } ?? 0
                            let whole = fresh.prefix(cutoff)
                            let lines = whole.split(separator: UInt8(ascii: "\n")).map { line in Self(file: current, bytes: line) }
                            return (current, start + Int64(cutoff), lines)
                        }
                        (held.file, held.offset, held.lines, held.failures) = (step.file, step.offset, step.lines, [])
                    } catch {
                        (held.lines, held.failures) = ([], [DomainError<DiagnosticReason>(subject: held.file.path(percentEncoded: false), error)])
                    }
                }
            for await held in reads where !held.lines.isEmpty || !held.failures.isEmpty { delivery.yield((held.lines, held.failures)) }
        } catch {
            delivery.yield(([], [DomainError<DiagnosticReason>(subject: file.path(percentEncoded: false), error)]))
        }
        do throws(Errno) {
            try box.close()
        } catch {
            delivery.yield(([], [DomainError<DiagnosticReason>(subject: file.path(percentEncoded: false), reason: .system(error))]))
        }
    }
}
