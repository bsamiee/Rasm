internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
package import Foundation
internal import Synchronization
internal import System

// --- [MODELS] --------------------------------------------------------------------------

package struct LogLine: Encodable, Sendable {
    package struct ReadConfiguration: Equatable, Sendable {
        package static let defaultMinimumBufferSize = 4096

        package var minimumBufferSize: Int

        package init(minimumBufferSize: Int = Self.defaultMinimumBufferSize) { self.minimumBufferSize = max(1, minimumBufferSize) }
    }

    package struct Folder: Codable, Hashable, Sendable {
        package let url: URL
        package let glob: String?

        package init(url: URL, glob: String? = nil) { (self.url, self.glob) = (url, glob) }

        func match(_ files: [URL]) throws(HostingError) -> [URL] {
            switch glob {
            case nil: return files
            case let glob?:
                let folded = try HostingError.catching(at: url) {
                    try url.ifPresent { try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false } == true
                }
                return files.filter { file in unsafe fnmatch(glob, file.lastPathComponent, folded ? FNM_CASEFOLD : 0) == 0 }
            }
        }

        func files() throws(HostingError) -> [URL] {
            try HostingError.catching(at: url) {
                let paths = try url.ifPresent { try FileManager.default.subpathsOfDirectory(atPath: url.path(percentEncoded: false)).map { path in url.appending(path: path) } } ?? []
                return try match(paths)
            }
        }
    }

    private struct Record: Decodable { let timestamp: Date }

    private final class SharedDescriptor: Sendable {
        private let state: Mutex<OwnedFileDescriptor?>

        init(_ descriptor: consuming OwnedFileDescriptor) { state = Mutex(.some(consume descriptor)) }

        func withDescriptor<Value>(_ body: (FileDescriptor) throws(Errno) -> Value) throws(Errno) -> Value {
            try state.withLock { held throws(Errno) in
                switch held?.descriptor {
                case let descriptor?: try body(descriptor)
                case nil: throw .badFileDescriptor
                }
            }
        }

        func close() throws(Errno) {
            let owned = state.withLock { held in held.take() }
            try owned?.close()
        }
    }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601)

    package let file: URL
    package let text: String

    init(file: URL, bytes: some Collection<UInt8>) { (self.file, text) = (file, String(decoding: bytes, as: UTF8.self)) }

    package var timestamp: Date? { Result { try Self.decoder.decode(Record.self, from: Data(text.utf8)) }[case: \.success]?.timestamp }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogLine {
    // --- [HISTORY]

    package static func newest(
        in folders: [Folder], since earliest: Date?, limit: Int, configuration: ReadConfiguration = .init(), where matching: (Self) -> Bool
    ) -> (lines: [Self], failures: [HostingError]) {
        let floor = earliest ?? .distantPast
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let listed: [Result<[URL], HostingError>] = folders.map { folder in Result { () throws(HostingError) in try folder.files() } }
        let files: [URL] = listed.flatMap { listing in listing[case: \.success] ?? [] }
        let read: [Result<[(line: Self, at: Date)], HostingError>] = files.map { file in
            Result { () throws(HostingError) in try readNewest(in: file, keys: keys, floor: floor, limit: limit, minimumBufferSize: configuration.minimumBufferSize, where: matching) }
        }
        let ranked = read.flatMap { result in result[case: \.success] ?? [] }
        let failures = listed.compactMap { listing in listing[case: \.failure] } + read.compactMap { result in result[case: \.failure] }
        return (ranked.min(count: max(limit, 0)) { first, second in first.at > second.at }.map(\.line), failures)
    }

    private static func readNewest(
        in file: URL, keys: Set<URLResourceKey>, floor: Date, limit: Int, minimumBufferSize: Int, where matching: (Self) -> Bool
    ) throws(HostingError) -> [(line: Self, at: Date)] {
        let values = try HostingError.catching(at: file) { try limit > 0 ? file.ifPresent { try file.resourceValues(forKeys: keys) } : nil }
        let modified = values.flatMap { values in values.isRegularFile == true && (values.contentModificationDate ?? .distantPast) >= floor ? values.contentModificationDate : nil }
        return try HostingError.catching(at: file) {
            try modified.map { modified in
                try file.ifPresent { try FileDescriptor.open(file.filePath, .readOnly, options: .closeOnExec) }.map { descriptor in
                    try OwnedFileDescriptor(descriptor).closing(file) { descriptor throws(FileError) in
                        let stat = try FileError.catching(as: FileError.system(file.filePath)) { () throws(Errno) in try descriptor.stat() }
                        let bufferSize = max(Int(stat.preferredIOBlockSize), minimumBufferSize)
                        let newline = UInt8(ascii: "\n")
                        let chunks = sequence(state: (end: stat.size, carried: [Data]())) { state -> Result<Data, Errno>? in
                            switch state.end {
                            case ...0: return nil
                            case let end:
                                let start = max(end - Int64(bufferSize), 0)
                                do throws(Errno) {
                                    let bytes = try descriptor.readData(fromAbsoluteOffset: start, length: Int(end - start))
                                    state.end = start
                                    let split = start > 0 ? bytes.firstIndex(of: newline) : nil
                                    switch (start, split) {
                                    case (1..., nil):
                                        state.carried.append(bytes)
                                        return .success(Data())
                                    case (_, let split):
                                        let head = split.map { bytes.index(after: $0) } ?? bytes.startIndex
                                        let complete = state.carried.reversed().reduce(into: Data(bytes[head...])) { record, fragment in record.append(fragment) }
                                        state.carried = split.map { [Data(bytes[..<$0])] } ?? []
                                        return .success(complete)
                                    }
                                } catch {
                                    state.end = 0
                                    return .failure(error)
                                }
                            }
                        }
                        let records = chunks.lazy.flatMap { read -> [Result<(line: Self, at: Date), Errno>] in
                            switch read {
                            case .failure(let failure): return [.failure(failure)]
                            case .success(let chunk):
                                let ranges = sequence(state: chunk.endIndex) { cursor -> Range<Int>? in
                                    switch cursor {
                                    case ...chunk.startIndex: return nil
                                    case let end:
                                        let previous = chunk[..<end].lastIndex(of: newline)
                                        let start = previous.map { chunk.index(after: $0) } ?? chunk.startIndex
                                        cursor = previous ?? chunk.startIndex
                                        return start..<end
                                    }
                                }
                                return ranges.filter { !$0.isEmpty }.map { range in
                                    let line = Self(file: file, bytes: chunk[range])
                                    return .success((line, line.timestamp ?? modified))
                                }
                            }
                        }
                        return try FileError.catching {
                            try withoutActuallyEscaping(matching) { matches in
                                let recent = records.prefix { read in
                                    switch read {
                                    case .success(let entry): entry.at >= floor
                                    case .failure: true
                                    }
                                }
                                return try recent.lazy.filter { read in
                                    switch read {
                                    case .success(let entry): matches(entry.line)
                                    case .failure: true
                                    }
                                }.prefix(limit).map { read in try read.get() }
                            }
                        }
                    }
                } ?? []
            } ?? []
        }
    }

    // --- [STREAM]

    package static func follow(in folder: Folder) -> some AsyncSequence<(lines: [Self], failures: [HostingError]), Never> & Sendable {
        let keys: Set<URLResourceKey> = [.fileIdentifierKey, .fileSizeKey]
        let baseline = Result { () throws(HostingError) in
            try folder.files().map { file throws(HostingError) in try HostingError.catching(at: file) { try file.ifPresent { try file.resourceValues(forKeys: keys) } } }
        }
        let sizes = Dictionary(
            (baseline[case: \.success] ?? []).compactMap { values -> (Inode, Int64)? in
                switch (values?.fileIdentifier, values?.fileSize) {
                case (let inode?, let size?): (Inode(inode), Int64(size))
                case (_, _): nil
                }
            }, uniquingKeysWith: max)
        let (batches, delivery) = AsyncStream<(lines: [Self], failures: [HostingError])>.makeStream()
        let initial: (followed: Set<Inode>, found: [(file: URL, descriptor: SharedDescriptor, from: Int64)]) = ([], [])
        let found = FileEvent.events(of: [folder.url]).reductions(into: initial) { held, batch in
            let listed = Result { () throws(HostingError) -> [URL] in
                let delivery =
                    switch batch {
                    case .success(let events): events
                    case .failure(let error): throw HostingError(.file(error))
                    }
                return switch delivery {
                case .events(let events, _) where !events.contains(where: \.mustScanSubDirs):
                    try HostingError.catching(at: folder.url) {
                        try folder.url.ifPresent { try folder.url.canonical().filePath }.map { root in
                            let paths = Set(
                                events.compactMap { event -> FilePath? in
                                    let path = event.url.filePath
                                    return path.starts(with: root) && event.inode.map { inode in held.followed.contains(inode) } != true
                                        ? FilePath(root: nil, path.components.dropFirst(root.components.count)) : nil
                                })
                            return try folder.match(paths.map { path in folder.url.appending(path: path.string) })
                        } ?? []
                    }
                case _: try folder.files()
                }
            }
            switch listed {
            case .failure(let failure):
                held.found = []
                delivery.yield(([], [failure]))
            case .success(let files):
                let results: [Result<(file: URL, descriptor: SharedDescriptor, inode: Inode)?, HostingError>] = files.map { file in
                    Result { () throws(HostingError) in try openFollowable(file, followed: &held.followed) }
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
                let report: (() -> Void)? = failures.isEmpty ? nil : { delivery.yield(([], failures)) }
                report?()
            }
        }
        delivery.yield(([], [baseline[case: \.failure]].compactMap(\.self)))
        let following = Task {
            await withDiscardingTaskGroup { group in
                await found.flatMap(\.found.async).forEach { item in group.addTask { await follow(item.file, through: item.descriptor, from: item.from, into: delivery) } }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        return batches
    }

    private static func openFollowable(_ file: URL, followed: inout Set<Inode>) throws(HostingError) -> (file: URL, descriptor: SharedDescriptor, inode: Inode)? {
        try HostingError.catching(at: file) {
            try file.ifPresent { try FileDescriptor.open(file.filePath, .readOnly, options: [.nonBlocking, .closeOnExec]) }.flatMap { descriptor in
                let box = SharedDescriptor(OwnedFileDescriptor(descriptor))
                do throws(Errno) {
                    let stat = try descriptor.stat()
                    let accepted = stat.type == .regular && followed.insert(stat.inode).inserted ? (file, box, stat.inode) : nil
                    try (accepted == nil ? box.close : nil)?()
                    return accepted
                } catch { return try AggregateError<any Error>.withCleanup({ throw error }, cleanup: box.close) }
            }
        }
    }

    private static func follow(_ file: URL, through box: SharedDescriptor, from offset: Int64, into delivery: AsyncStream<(lines: [Self], failures: [HostingError])>.Continuation) async {
        do throws(Errno) {
            let stream = try box.withDescriptor { descriptor throws(Errno) in try FileEvent.events(of: descriptor, eventMask: [.write, .extend, .rename, .delete]) }
            let events = stream.map { flags in flags.map(DispatchSource.FileSystemEvent.init(rawValue:)) }.prefix { event in event?.contains(.delete) != true }
            let deleted: [DispatchSource.FileSystemEvent?] = [.delete]
            let initial: (file: URL, offset: Int64, lines: [Self], failures: [HostingError]) = (file, offset, [], [])
            let reads = chain(events, deleted.async).reductions(into: initial) { held, event in
                do throws(Errno) {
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
                } catch { (held.lines, held.failures) = ([], [HostingError(.at(held.file, HostingError(.system(error))))]) }
            }
            await reads.filter { !$0.lines.isEmpty || !$0.failures.isEmpty }.forEach { held in delivery.yield((held.lines, held.failures)) }
        } catch { delivery.yield(([], [HostingError(.at(file, HostingError(.system(error))))])) }
        do throws(Errno) { try box.close() } catch { delivery.yield(([], [HostingError(.at(file, HostingError(.system(error))))])) }
    }
}
