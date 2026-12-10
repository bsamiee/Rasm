import AsyncAlgorithms
import CasePathsCore
import Darwin
import Dispatch
import Encoding
import Errors
import Files
package import Foundation
import Synchronization
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct LogLine: Encodable, Sendable {
    package struct Folder: Codable, Hashable, Sendable {
        package let url: URL
        package let glob: String?

        package init(url: URL, glob: String? = nil) { (self.url, self.glob) = (url, glob) }

        func match(_ files: [URL]) throws(DiagnosticError) -> [URL] {
            guard let glob else { return files }
            let insensitive: Bool? = try Result { () throws -> Bool? in
                try url.ifPresent { () throws -> Bool in
                    try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false
                }
            }
            .mapError { error in DiagnosticError(subject: url.path(percentEncoded: false), error) }
            .get()
            let folded = insensitive == true
            return files.filter { file in unsafe fnmatch(glob, file.lastPathComponent, folded ? FNM_CASEFOLD : 0) == 0 }
        }

        func files() throws(DiagnosticError) -> [URL] {
            let paths = try Result(catching: {
                try url.ifPresent { try FileManager.default.subpathsOfDirectory(atPath: url.path(percentEncoded: false)).map { path in url.appending(path: path) } } ?? []
            })
            .mapError { error in DiagnosticError(subject: url.path(percentEncoded: false), error) }
            .get()
            return try match(paths)
        }
    }

    private struct Record: Decodable {
        let timestamp: Date
    }

    private final class DescriptorBox: Sendable {
        private let state: Mutex<FileDescriptor?>

        init(_ descriptor: FileDescriptor) { state = Mutex(descriptor) }

        func withDescriptor<Value, Failure: Error>(_ body: (FileDescriptor) throws(Failure) -> Value) throws -> Value {
            try state.withLock { held in
                guard let descriptor = held else { throw Errno.badFileDescriptor }
                return try body(descriptor)
            }
        }

        func close() throws(Errno) {
            try state.withLock { held in held.take() }?.closeTyped()
        }

        deinit {
            if let descriptor = state.withLock({ held in held.take() }) {
                _ = Darwin.close(descriptor.rawValue)
            }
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

    package static func newest(in folders: [Folder], since earliest: Date?, limit: Int, where matching: (Self) -> Bool) -> (lines: [Self], failures: [DiagnosticError]) {
        let floor = earliest ?? .distantPast
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let listed: [Result<[URL], DiagnosticError>] = folders.map { folder in Result { () throws(DiagnosticError) in try folder.files() } }
        let files: [URL] = listed.flatMap { listing in listing[case: \.success] ?? [] }
        let read: [Result<[(line: Self, at: Date)], DiagnosticError>] = files.map { file in
            Result { try readNewest(in: file, keys: keys, floor: floor, limit: limit, where: matching) }
                .mapError { error in DiagnosticError(subject: file.path(percentEncoded: false), error) }
        }
        let ranked = read.flatMap { result in result[case: \.success] ?? [] }
        let failures = listed.compactMap { listing in listing[case: \.failure] } + read.compactMap { result in result[case: \.failure] }
        return (ranked.sorted { first, second in first.at > second.at }.prefix(limit).map(\.line), failures)
    }

    private static func firstNewline(in bytes: Span<UInt8>) -> Int? {
        bytes.indices.first { index in bytes[index] == UInt8(ascii: "\n") }
    }

    private static func reversedLineRanges(in data: Data, from floor: Int) -> some Sequence<Range<Int>> {
        sequence(state: data.count) { cursor in
            let bytes = data.span
            while cursor > floor {
                let end = cursor
                let previous = (floor..<end).reversed().first { index in bytes[index] == UInt8(ascii: "\n") }
                let start = previous.map { index in index + 1 } ?? floor
                cursor = previous ?? floor
                if start < end { return start..<end }
            }
            return nil
        }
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
            var (end, carried, found, older) = (stat.size, Data(), [(line: Self, at: Date)](), false)
            while end > 0, found.count < limit, !older {
                let start = max(end - Int64(bufferSize), 0)
                let read = try descriptor.readData(fromAbsoluteOffset: start, length: Int(end - start))
                let chunk = carried.isEmpty ? read : read + carried
                let splitOffset = start > 0 ? firstNewline(in: chunk.span) : nil
                if start > 0, splitOffset == nil {
                    (end, carried) = (start, chunk)
                    continue
                }
                for range in reversedLineRanges(in: chunk, from: splitOffset.map { offset in offset + 1 } ?? 0) {
                    let line = Self(file: file, bytes: chunk[range])
                    let at = line.timestamp ?? modified
                    guard at >= floor else {
                        older = true
                        break
                    }
                    guard matching(line) else { continue }
                    found.append((line, at))
                    if found.count >= limit { break }
                }
                (end, carried) = (start, splitOffset.map { offset in Data(chunk[..<offset]) } ?? Data())
            }
            return found
        }
    }

    // --- [STREAM]

    package static func follow(in folder: Folder) -> some AsyncSequence<(lines: [Self], failures: [DiagnosticError]), Never> & Sendable {
        let keys: Set<URLResourceKey> = [.fileIdentifierKey, .fileSizeKey]
        let baseline = Result { () throws(DiagnosticError) in
            try folder.files().map { file throws(DiagnosticError) in
                try Result(catching: { try file.ifPresent { try file.resourceValues(forKeys: keys) } })
                    .mapError { error in DiagnosticError(subject: file.path(percentEncoded: false), error) }
                    .get()
            }
        }
        let sizes = Dictionary(
            (baseline[case: \.success] ?? []).compactMap { values -> (Inode, Int64)? in
                guard let inode = values?.fileIdentifier, let size = values?.fileSize else { return nil }
                return (Inode(inode), Int64(size))
            },
            uniquingKeysWith: max,
        )
        let (batches, delivery) = AsyncStream<(lines: [Self], failures: [DiagnosticError])>.makeStream()
        let initial: (followed: Set<Inode>, found: [(file: URL, descriptor: DescriptorBox, from: Int64)]) = ([], [])
        let found = FileEvent.events(of: [folder.url]).reductions(into: initial) { held, batch in
            let listed = Result { () throws(DiagnosticError) -> [URL] in
                let delivery = try batch.mapError { error in DiagnosticError(subject: error.subject, reason: .file(error)) }.get()
                guard case .events(let events, _) = delivery, !events.contains(where: \.mustScanSubDirs) else { return try folder.files() }
                guard
                    let root = try Result(catching: { try folder.url.ifPresent { try folder.url.canonical().filePath } })
                        .mapError({ error in DiagnosticError(subject: folder.url.path(percentEncoded: false), error) })
                        .get()
                else { return [] }
                let paths = Set(
                    events.compactMap { event -> FilePath? in
                        let path = event.url.filePath
                        return path.starts(with: root) && event.inode.map { inode in held.followed.contains(inode) } != true
                            ? FilePath(root: nil, path.components.dropFirst(root.components.count)) : nil
                    }
                )
                return try folder.match(paths.map { path in folder.url.appending(path: path.string) })
            }
            switch listed {
                case .failure(let failure):
                    held.found = []
                    delivery.yield(([], [failure]))
                case .success(let files):
                    let results = files.map { file in
                        Result { try openFollowable(file, followed: &held.followed) }
                            .mapError { error in DiagnosticError(subject: file.path(percentEncoded: false), error) }
                    }
                    held.found = results.compactMap { result in
                        if case .success(let entry?) = result { (entry.file, entry.descriptor, sizes[entry.inode] ?? 0) } else { nil }
                    }
                    let failures = results.compactMap { result in
                        if case .failure(let error) = result { error } else { nil }
                    }
                    if !failures.isEmpty { delivery.yield(([], failures)) }
            }
        }
        let following = Task {
            await withDiscardingTaskGroup { group in
                for await (file, box, from) in found.flatMap(\.found.async) {
                    group.addTask { await follow(file, through: box, from: from, into: delivery) }
                }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        delivery.yield(([], [baseline[case: \.failure]].compactMap(\.self)))
        return batches
    }

    private static func openFollowable(_ file: URL, followed: inout Set<Inode>) throws -> (file: URL, descriptor: DescriptorBox, inode: Inode)? {
        guard let descriptor = try file.ifPresent({ try FileDescriptor.open(file.filePath, .readOnly, options: [.nonBlocking, .closeOnExec]) }) else { return nil }
        let box = DescriptorBox(descriptor)
        do throws(Errno) {
            let stat = try descriptor.stat()
            guard stat.type == .regular, followed.insert(stat.inode).inserted else {
                try box.close()
                return nil
            }
            return (file, box, stat.inode)
        } catch {
            switch Result(catching: box.close) {
                case .success: throw error
                case .failure(let closing): throw AggregateError<Errno>(first: error, remaining: [closing])
            }
        }
    }

    private static func follow(_ file: URL, through box: DescriptorBox, from offset: Int64, into delivery: AsyncStream<(lines: [Self], failures: [DiagnosticError])>.Continuation) async {
        let opened = Result {
            try box.withDescriptor { descriptor throws(Errno) in
                try FileEvent.events(of: descriptor, eventMask: [.write, .extend, .rename, .delete])
            }
        }
        .mapError { error in DiagnosticError(subject: file.path(percentEncoded: false), error) }
        switch opened {
            case .failure(let error):
                delivery.yield(([], [error]))
            case .success(let stream):
                let events = stream.map { raw in raw.map(DispatchSource.FileSystemEvent.init(rawValue:)) }.prefix { event in event?.contains(.delete) != true }
                let deleted: [DispatchSource.FileSystemEvent?] = [.delete]
                let initial: (file: URL, offset: Int64, lines: [Self], failures: [DiagnosticError]) = (file, offset, [], [])
                let reads = chain(events, deleted.async)
                    .reductions(into: initial) { held, event in
                        do {
                            let step: (file: URL, offset: Int64, lines: [Self]) = try box.withDescriptor { descriptor in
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
                            (held.lines, held.failures) = ([], [DiagnosticError(subject: held.file.path(percentEncoded: false), error)])
                        }
                    }
                for await held in reads where !held.lines.isEmpty || !held.failures.isEmpty { delivery.yield((held.lines, held.failures)) }
        }
        do throws(Errno) {
            try box.close()
        } catch {
            delivery.yield(([], [DiagnosticError(subject: file.path(percentEncoded: false), reason: .system(error))]))
        }
    }
}
