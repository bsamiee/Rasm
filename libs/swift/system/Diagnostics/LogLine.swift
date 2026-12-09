import AsyncAlgorithms
import CasePathsCore
import Encoding
package import Files
package import Foundation
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct LogLine: Encodable, Sendable {
    package struct Folder: Codable, Hashable, Sendable {
        package let url: URL
        package let glob: String?

        package init(url: URL, glob: String? = nil) { (self.url, self.glob) = (url, glob) }

        func match(_ files: [URL]) throws(FileFailure) -> [URL] {
            guard let glob else { return files }
            let folded = try FileFailure.ifPresent(url) { try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames } == false
            return files.filter { file in unsafe fnmatch(glob, file.lastPathComponent, folded ? FNM_CASEFOLD : 0) == 0 }
        }

        func files() throws(FileFailure) -> [URL] {
            try match(FileFailure.ifPresent(url) { try FileManager.default.subpathsOfDirectory(atPath: url.path(percentEncoded: false)).map { path in url.appending(path: path) } } ?? [])
        }
    }

    private struct Record: Decodable {
        let timestamp: Date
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

    package static func newest(in folders: [Folder], since earliest: Date?, limit: Int, where matching: (Self) -> Bool) -> (lines: [Self], failures: [FileFailure]) {
        let floor = earliest ?? .distantPast
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let listed = folders.map { folder in Result { () throws(FileFailure) in try folder.files() } }
        var (ranked, failures): ([(line: Self, at: Date)], [FileFailure]) = ([], listed.compactMap { listing in listing[case: \.failure] })
        for file in listed.flatMap({ listing in listing[case: \.success] ?? [] }) {
            do {
                let values = try file.ifPresent { try file.resourceValues(forKeys: keys) }
                guard let values, values.isRegularFile == true, let modified = values.contentModificationDate, modified >= floor,
                    let descriptor = try file.ifPresent({ try FileDescriptor.open(file.filePath, .readOnly, options: .closeOnExec) })
                else { continue }
                let stat = try descriptor.stat()
                let bufferSize = max(Int(stat.preferredIOBlockSize), 4096)
                var (end, carried, kept, older) = (stat.size, Data(), 0, false)
                defer { try? descriptor.close() }
                while end > 0, kept < limit, !older {
                    let start = max(end - Int64(bufferSize), 0)
                    let read = try readBytes(from: descriptor, offset: start, length: Int(end - start))
                    let pieces: [Data] = (read + carried).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
                    let rawLines: [Self] = pieces.dropFirst(start > 0 ? 1 : 0).reversed().filter { piece in !piece.isEmpty }
                        .map { piece in Self(file: file, bytes: piece) }
                    let lines: [(line: Self, at: Date)] = rawLines.map { line in (line: line, at: line.timestamp ?? modified) }
                    let current = lines.prefix { line in line.at >= floor }
                    let found = current.filter { line in matching(line.line) }.prefix(limit - kept)
                    (end, carried, kept, older) = (start, start > 0 ? pieces[0] : Data(), kept + found.count, current.count < lines.count)
                    ranked += found
                }
            } catch {
                failures.append(FileFailure(file: file, error))
            }
        }
        return (ranked.sorted { first, second in first.at > second.at }.prefix(limit).map(\.line), failures)
    }

    private static func readBytes(from descriptor: FileDescriptor, offset: Int64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        var data = Data(count: length)
        let count = try unsafe data.withUnsafeMutableBytes { buffer in try unsafe descriptor.read(fromAbsoluteOffset: offset, into: buffer) }
        if count < length { data.count = count }
        return data
    }

    // --- [STREAM]

    package static func follow(in folder: Folder) -> some AsyncSequence<(lines: [Self], failures: [FileFailure]), Never> & Sendable {
        let keys: Set<URLResourceKey> = [.fileIdentifierKey, .fileSizeKey]
        let baseline = Result { () throws(FileFailure) in
            try folder.files().map { file throws(FileFailure) in try FileFailure.ifPresent(file) { try file.resourceValues(forKeys: keys) } }
        }
        let sizes = Dictionary(
            (baseline[case: \.success] ?? []).compactMap { values -> (Inode, Int64)? in
                guard let inode = values?.fileIdentifier, let size = values?.fileSize else { return nil }
                return (Inode(inode), Int64(size))
            },
            uniquingKeysWith: max,
        )
        let (batches, delivery) = AsyncStream<(lines: [Self], failures: [FileFailure])>.makeStream()
        let initial: (followed: Set<Inode>, found: [(file: URL, handle: FileHandle, from: Int64)]) = ([], [])
        let found = FileEvent.events(of: [folder.url]).reductions(into: initial) { held, batch in
            let listed = Result { () throws(FileFailure) -> [URL] in
                guard case .events(let events, _) = try batch.get(), !events.contains(where: \.mustScanSubDirs) else { return try folder.files() }
                guard let root = try FileFailure.ifPresent(folder.url, { try folder.url.canonical().filePath }) else { return [] }
                let paths = Set(
                    events.compactMap { event -> FilePath? in
                        let path = event.url.filePath
                        return path.starts(with: root) && event.inode.map { inode in held.followed.contains(inode) } != true
                            ? FilePath(root: nil, path.components.dropFirst(root.components.count)) : nil
                    }
                )
                return try folder.match(paths.map { path in folder.url.appending(path: path.string) })
            }
            var failures = [listed[case: \.failure]].compactMap(\.self)
            held.found = []
            for file in listed[case: \.success] ?? [] {
                do throws(FileFailure) {
                    guard let descriptor = try FileFailure.ifPresent(file, { try FileDescriptor.open(file.filePath, .readOnly, options: [.nonBlocking, .closeOnExec]) }) else { continue }
                    let handle = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: true)
                    guard let stat = try FileFailure.ifPresent(file, { try descriptor.stat() }), stat.type == .regular, held.followed.insert(stat.inode).inserted else { continue }
                    held.found.append((file, handle, sizes[stat.inode] ?? 0))
                } catch {
                    failures.append(error)
                }
            }
            if !failures.isEmpty { delivery.yield(([], failures)) }
        }
        let following = Task {
            await withDiscardingTaskGroup { group in
                for await (file, handle, from) in found.flatMap(\.found.async) {
                    group.addTask { await follow(file, through: handle, from: from, into: delivery) }
                }
            }
            delivery.finish()
        }
        delivery.onTermination = { _ in following.cancel() }
        delivery.yield(([], [baseline[case: \.failure]].compactMap(\.self)))
        return batches
    }

    private static func follow(_ file: URL, through handle: FileHandle, from offset: Int64, into delivery: AsyncStream<(lines: [Self], failures: [FileFailure])>.Continuation) async {
        let descriptor = FileDescriptor(rawValue: handle.fileDescriptor)
        let events: AsyncPrefixWhileSequence<AsyncStream<DispatchSource.FileSystemEvent?>> = FileEvent.events(of: handle, eventMask: [.write, .extend, .rename, .delete]).prefix { event in
            event?.contains(.delete) != true
        }
        let deleted: [DispatchSource.FileSystemEvent?] = [.delete]
        let initial: (file: URL, offset: Int64, lines: [Self], failures: [FileFailure]) = (file, offset, [], [])
        let reads = chain(events, deleted.async)
            .reductions(into: initial) { held, event in
                do {
                    if event?.contains(.rename) == true { held.file = URL(filePath: try descriptor.path().string) }
                    let stat = try descriptor.stat()
                    let start = held.offset <= stat.size ? held.offset : 0
                    let fresh = try readBytes(from: descriptor, offset: start, length: Int(max(stat.size - start, 0)))
                    let whole = fresh[..<(fresh.lastIndex(of: UInt8(ascii: "\n")).map { end in end + 1 } ?? fresh.startIndex)]
                    let current = held.file
                    (held.offset, held.lines, held.failures) = (start + Int64(whole.count), whole.split(separator: UInt8(ascii: "\n")).map { line in Self(file: current, bytes: line) }, [])
                } catch {
                    (held.lines, held.failures) = ([], [FileFailure(file: held.file, error)])
                }
            }
        for await held in reads where !held.lines.isEmpty || !held.failures.isEmpty { delivery.yield((held.lines, held.failures)) }
    }
}
