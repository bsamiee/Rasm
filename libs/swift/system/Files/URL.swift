internal import Darwin
public import Encoding
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension URL {
    public enum Durability: Sendable {
        case atomic
        case ordered
        case persisted
        case persistedWithDirectory

        var directoryAccess: FileDescriptor.AccessMode { flushes.directory.isEmpty ? .init(rawValue: O_SEARCH) : .readOnly }

        fileprivate var flushes: (file: [FileDescriptor.Flush], directory: [FileDescriptor.Flush]) {
            switch self {
            case .atomic: ([], [])
            case .ordered: ([.barrier], [])
            case .persisted: ([.full], [])
            case .persistedWithDirectory: ([.barrier], [.full])
            }
        }
    }

    private struct Place: Equatable {
        let path: FilePath
        let folder: Stat.Identity
        let occupant: Stat.Identity?

        init(of request: FilePath, creatingParents: Bool = false) throws(FileError) {
            let path = try FileError.catching(at: request) { try request.followingLinks(creatingParents: creatingParents).path }
            let (folder, entry) = try FileError.catching(at: path) { (try path.removingLastComponent().stat().identity, try path.status(followingLinks: false)) }
            try FileError.require(entry?.type != .directory, .system(.isDirectory, at: path))
            (self.path, self.folder, occupant) = (path, folder, entry?.identity)
        }
    }

    public var localPath: FilePath { get throws(FileError) { try FileError.require(FilePath(self), or: .invalidPath(self)) } }

    // --- [PATHS]

    public func canonical() throws(FileError) -> URL {
        let path = try localPath
        return try FileError.catching(at: path) { try path.resolved() }.url(isDirectory: hasDirectoryPath)
    }

    public func status(followingLinks: Bool = true) throws(FileError) -> Stat? {
        let path = try localPath
        return try FileError.catching(at: path) { try path.status(followingLinks: followingLinks) }
    }

    // --- [ITEMS]

    public func contents() throws(FileError) -> Data? { try FileError.ifPresent(self) { try Data(contentsOf: self) } }

    public func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite, durability: Durability = .ordered) throws(FileError) {
        try writeAtomically(data, permissions: permissions, durability: durability, synchronize: { file, flush throws(Errno) in try FileDescriptor.synchronize([file], flush) })
    }

    func writeAtomically(
        _ data: Data, permissions: FilePermissions = .ownerReadWrite, durability: Durability = .ordered, synchronize: (FileDescriptor, FileDescriptor.Flush) throws(Errno) -> Void,
        rename: (FilePath, FilePath, FileDescriptor, FilePath.RenameOptions) throws(Errno) -> Void = { stage, name, directory, options throws(Errno) in
            try stage.rename(to: name, relativeTo: directory, options: options)
        }
    ) throws(FileError) {
        let request = try localPath
        try FileError.require(!hasDirectoryPath && request.lastComponent?.kind == .regular, .invalidPath(self))
        let place = try Place(of: request, creatingParents: true)
        let (folder, name) = (place.path.removingLastComponent(), FilePath(root: nil, place.path.components.suffix(1)))
        let parent = OwnedFileDescriptor(try FileError.catching(at: folder) { try FileDescriptor.open(folder, durability.directoryAccess, options: [.directory, .closeOnExec]) })
        defer { extendLifetime(parent) }
        let directory = parent.descriptor
        let staged = FilePath(".\(UUID().uuidString).tmp")
        let (file, identity) = try FileError.catching(at: folder.pushing(staged)) { () throws(any Error) -> (FileDescriptor, Stat.Identity) in
            let options: FileDescriptor.OpenOptions = [.create, .exclusiveCreate, .closeOnExec]
            let file = OwnedFileDescriptor(try FileDescriptor.open(staged, relativeTo: directory, .writeOnly, options: options, permissions: .ownerReadWrite))
            let identity = try file.descriptor.stat().identity
            return (file.relinquish(), identity)
        }
        func stage() throws(Errno) -> FilePath? { try staged.status(followingLinks: false, relativeTo: directory)?.identity == identity ? staged : nil }
        do {
            let temporary = folder.pushing(staged)
            try FileError.withCleanup { () throws(FileError) in
                try FileError.catching(at: temporary) {
                    _ = try file.writeAll(data)
                    _ = try fileCall(retryingInterrupts: true) { fchmod(file.rawValue, permissions.rawValue) }
                    try durability.flushes.file.forEach { flush throws(Errno) in try synchronize(file, flush) }
                }
            } cleanup: { () throws(FileError) in
                try FileError.catching(at: temporary) { try OwnedFileDescriptor(file).close() }
            }
            let matches = try Place(of: request) == place && directory.stat().identity == place.folder && name.status(followingLinks: false, relativeTo: directory)?.identity == place.occupant
            try Errno.require(matches, .resourceBusy)
            try rename(Errno.require(stage(), or: .resourceBusy), name, directory, place.occupant == nil ? .exclusive : [])
        } catch {
            let left = FileError.failure { () throws(FileError) in try FileError.catching(at: folder.pushing(staged)) { try stage()?.unlink(relativeTo: directory) } }
            throw FileError(classifying: error, at: place.path).adding([left])
        }
        do throws(Errno) { try durability.flushes.directory.forEach { flush throws(Errno) in try synchronize(directory, flush) } } catch { throw FileError.replacementCommitted(place.path, error) }
    }

    @discardableResult public func remove() throws(FileError) -> Bool { try FileError.ifPresent(self) { try FileManager.default.removeItem(at: self) } != nil }

    @discardableResult public func trash() throws(FileError) -> URL? {
        try FileError.catching(at: localPath) {
            var resulting: NSURL?
            try unsafe FileManager.default.trashItem(at: self, resultingItemURL: &resulting)
            return resulting as URL?
        }
    }

    // --- [DIRECTORIES]

    public func createDirectory(permissions: FilePermissions? = nil) throws(FileError) {
        try FileError.catching(at: localPath) {
            try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true, attributes: permissions.map { permissions in [.posixPermissions: permissions.rawValue] })
        }
    }

    package func entries(descending: Bool = false, among files: [URL]? = nil, where isWanted: (URL) -> Bool = { _ in true }) -> [(url: URL, status: Result<Stat?, FileError>)] {
        var refused: [(url: URL, status: Result<Stat?, FileError>)] = []
        let listed = Result { () throws(FileError) -> [URL] in
            switch files {
            case let files?: files
            case nil where descending:
                try FileError.ifPresent(self) { () throws(any Error) -> [URL] in
                    let entries = FileManager.default.enumerator(at: try canonical(), includingPropertiesForKeys: nil) { file, error in
                        refused.append((file, Result { () throws(FileError) -> Stat? in try FileError.ifPresent(file) { () throws(any Error) -> Stat in throw error } }))
                        return true
                    }
                    switch entries {
                    case let contents?: return contents.compactMap { entry in entry as? URL }
                    case nil:
                        _ = try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil)
                        throw FileError.system(.ioError, at: try localPath)
                    }
                } ?? []
            case nil: try FileError.ifPresent(self) { try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? []
            }
        }
        return switch listed {
        case .success(let files): refused + files.filter(isWanted).map { file in (url: file, status: Result { () throws(FileError) -> Stat? in try file.status(followingLinks: false) }) }
        case .failure(let failure): [(self, .failure(failure))]
        }
    }

    public func withTemporaryDirectory<Value, Failure: AggregateError & ClassifyingError>(prefix: String? = nil, _ body: (URL) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let (outcome, removed) = try await Failure.catching { try await inTemporaryDirectory(prefix: prefix, body) }
        return try outcome.joined(with: removed.map { failure in Failure(failure) })
    }

    @_disfavoredOverload public func withTemporaryDirectory<Value, Failure: Error>(prefix: String? = nil, _ body: (URL) async throws(Failure) -> Value) async throws(any Error) -> Value {
        let (outcome, removed) = try await inTemporaryDirectory(prefix: prefix, body)
        return try outcome.joined(with: removed)
    }

    private func inTemporaryDirectory<Value, Failure: Error>(
        prefix: String?, _ body: (URL) async throws(Failure) -> Value
    ) async throws(FileError) -> (outcome: Result<Value, Failure>, removed: FileError?) {
        let directory = appending(component: [prefix, UUID().uuidString].compactMap(\.self).joined(separator: "-"), directoryHint: .isDirectory)
        try createDirectory()
        try FileError.catching(at: directory.localPath) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
        }
        let outcome = await Result { () async throws(Failure) in try await body(directory) }
        return (outcome, FileError.failure { () throws(FileError) in _ = try directory.remove() })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence<URL> {
    public func withSecurityScope<Value, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        let accessed = filter { url in url.startAccessingSecurityScopedResource() }
        defer { accessed.forEach { url in url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    public func withSecurityScope<Value, Failure: Error>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let accessed = filter { url in url.startAccessingSecurityScopedResource() }
        defer { accessed.forEach { url in url.stopAccessingSecurityScopedResource() } }
        return try await body()
    }
}
