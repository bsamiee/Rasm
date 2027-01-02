internal import Concurrency
internal import Darwin
public import Encoding
public import Foundation
internal import Security
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension URL {
    public enum Replacement: Sendable, Equatable {
        case any
        case matching(Stat.Revision?)
    }

    public enum Durability: Sendable {
        case atomic
        case ordered
        case persisted
        case persistedWithDirectory

        fileprivate var flushes: (file: FileDescriptor.Flush?, directory: FileDescriptor.Flush?) {
            switch self {
            case .atomic: (nil, nil)
            case .ordered: (.barrier, nil)
            case .persisted: (.full, nil)
            case .persistedWithDirectory: (.barrier, .full)
            }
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

    // --- [APPLICATION_GROUPS]

    public static func applicationGroup(_ identifier: String? = nil) throws(FileError) -> URL {
        let group =
            switch identifier {
            case let group?: group
            case nil: try applicationGroupIdentifier()
            }
        return try FileError.require(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group), or: .applicationGroupUnavailable(group))
    }

    public static func applicationGroupIdentifier() throws(FileError) -> String {
        var refusal: Unmanaged<CFError>?
        let groups = SecTaskCreateFromSelf(nil).flatMap { task in unsafe SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, &refusal) }
        let failure = unsafe refusal?.takeRetainedValue()
        try failure.map { error in FileError(error) }?.raise()
        return try applicationGroupIdentifier(in: groups as? [String] ?? [])
    }

    static func applicationGroupIdentifier(in groups: [String]) throws(FileError) -> String { try FileError.require(groups.count == 1 ? groups.first : nil, or: .applicationGroupUnavailable(nil)) }

    // --- [ITEMS]

    public func contents(maximumBytes: Int? = nil, attempts: Int = 2) throws(FileError) -> Data? { try readRegularFile(maximumBytes: maximumBytes, attempts: attempts) { $0 }?.value }

    package func readRegularFile<Value>(
        reusing previous: (value: Value, revision: Stat.Revision)? = nil, maximumBytes: Int?, attempts: Int, _ decode: (Data) throws(any Error) -> Value
    ) throws(FileError) -> (value: Value, revision: Stat.Revision)? {
        let path = try localPath
        let limit = maximumBytes ?? Int.max
        try FileError.require(attempts > 0 && limit >= 0, .system(.invalidArgument, at: path))
        func open() throws(FileError) -> FileDescriptor? {
            try FileError.checkCancellation()
            return try FileError.catching(at: path) {
                try FileError.ifPresent { () throws(Errno) in try FileDescriptor.open(path, relativeTo: .workingDirectory, .readOnly, options: [.nonBlocking, .closeOnExec]) }
            }
        }
        func read(_ file: FileDescriptor, _ status: Stat) throws(FileError) -> Value {
            try FileError.catching(at: path) {
                try Errno.require(status.type == .regular, status.type == .directory ? .isDirectory : .invalidArgument)
                let size = Int(status.size)
                try Errno.require(size >= 0, .ioError)
                try Errno.require(size <= limit, .fileTooLarge)
                switch previous {
                case let accepted? where accepted.revision == status.revision: return accepted.value
                default:
                    let block = min(max(1, status.preferredIOBlockSize), Int(CInt.max) - 1)
                    var data = Data()
                    func fill() throws(Errno) -> Int {
                        let offset = data.count
                        let remaining = size - offset
                        let end = remaining <= block && size < Int.max ? size + 1 : offset + min(block, remaining)
                        data.count = end
                        let count = try file.read(fromAbsoluteOffset: Int64(offset), into: data.mutableBytes._consumingExtracting(offset..<end))
                        try Errno.require(count <= remaining, size == limit ? .fileTooLarge : .resourceBusy)
                        try Errno.require(count > 0 || remaining == 0, .ioError)
                        data.count = offset + count
                        return remaining - count
                    }
                    while case let remaining = try fill(), remaining > 0 { try FileError.checkCancellation() }
                    try FileError.checkCancellation()
                    return try decode(data)
                }
            }
        }
        var remaining = attempts
        while let file = try open() {
            let owner = OwnedFileDescriptor(file)
            let outcome = Result { () throws(FileError) -> (Value, Stat.Revision)? in
                let opened = try FileError.catching(at: path) { try file.stat() }
                let decoded = Result { () throws(FileError) in try read(file, opened) }
                try FileError.checkCancellation()
                let named = try FileError.catching(at: path) { try path.status() }
                return try named?.contentVersion == opened.contentVersion ? (decoded.get(), opened.revision) : nil
            }
            switch try outcome.joined(with: owner.close(at: path)) {
            case let current?: return current
            case nil:
                remaining -= 1
                try FileError.require(remaining > 0, .system(.resourceBusy, at: path))
            }
        }
        return nil
    }

    public func writeAtomically(_ data: Data, permissions: FilePermissions? = .ownerReadWrite, durability: Durability = .ordered, replacing condition: Replacement = .any) throws(FileError) {
        try replaceContents(data, permissions: permissions, durability: durability, replacing: condition).warning?.raise()
    }

    func replaceContents(
        _ data: Data, permissions: FilePermissions? = .ownerReadWrite, durability: Durability = .ordered, replacing condition: Replacement = .any, preservingVersion: Bool = false,
        synchronize: ((FileDescriptor, FileDescriptor.Flush) throws(Errno) -> Void)? = nil, rename: ((FilePath, FilePath, FileDescriptor, FilePath.RenameOptions) throws(Errno) -> Void)? = nil
    ) throws(FileError) -> (status: Stat, warning: FileError?) {
        let request = try localPath
        try FileError.require(!hasDirectoryPath && request.lastComponent?.kind == .regular, .invalidPath(self))
        let replacing = condition != .matching(nil)
        func route(creatingParents: Bool) throws(Errno) -> (path: FilePath, links: [Stat.Identity]) {
            var links: [FilePath] = []
            let path = try request.followingLinks(creatingParents: creatingParents, followingLast: replacing) { links.append($0) }
            return (path, try links.map { link throws(Errno) in try link.stat(followTargetSymlink: false).identity })
        }
        let (path, links) = try FileError.catching(at: request) { try route(creatingParents: condition == .any || !replacing) }
        let folder = path.removingLastComponent()
        let identity = try FileError.catching(at: folder) { try folder.status(followingLinks: false)?.identity }
        let occupant = try FileError.catching(at: path) { try request.status(followingLinks: replacing)?.contentVersion }
        try FileError.require(condition == .any || condition == .matching(occupant?.revision), .system(replacing ? .resourceBusy : .fileExists, at: path))
        try FileError.require(path.lastComponent?.kind == .regular && occupant?.type != .directory, .system(.isDirectory, at: path))
        let mode = permissions ?? occupant?.permissions ?? .ownerReadWrite
        let flushes = durability.flushes
        func flush(_ descriptor: FileDescriptor, _ action: FileDescriptor.Flush?) throws(Errno) {
            switch (action, synchronize) {
            case (let action?, let synchronize?): try synchronize(descriptor, action)
            default: try action?.synchronize(descriptor)
            }
        }
        let access: FileDescriptor.AccessMode = flushes.directory == nil ? .search : .readOnly
        var versionFailure: FileError?
        let written = try StagedFile.write(
            to: path, in: identity, access: access, synchronizeDirectory: { directory throws(Errno) in try flush(directory, flushes.directory) }, committed: { .replacementCommitted(path, $0) },
            { stage throws(FileError) in
                let owner = try FileError.catching(at: stage.path) { try stage.create(.writeOnly) }
                let file = owner.descriptor
                let failure = FileError.failure { () throws(FileError) in
                    try FileError.catching(at: stage.path) {
                        _ = try file.writeAll(data)
                        _ = try fileCall(retryingInterrupts: true) { fchmod(file.rawValue, mode.rawValue) }
                    }
                }
                return try stage.publish(
                    owner, after: failure, synchronize: { file throws(Errno) in try flush(file, flushes.file) },
                    { written throws(FileError) in
                        try FileError.require(written.size == data.count, .system(.resourceBusy, at: stage.path))
                        let previous = preservingVersion && occupant != nil ? path.url : nil
                        versionFailure = previous.flatMap { item in
                            FileError.failure { () throws(FileError) in
                                try FileError.catching(at: path) {
                                    try Errno.require(path.status()?.contentVersion == occupant, .resourceBusy)
                                    _ = try NSFileVersion.addOfItem(at: item, withContentsOf: item)
                                }
                            }
                        }
                        try FileError.catching(at: path) {
                            try Errno.require(route(creatingParents: false) == (path, links), .resourceBusy)
                            try stage.rename(written, replacing: occupant, using: rename)
                        }
                    })
            })
        return (written.status, FileError([versionFailure, written.warning]))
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
        return try outcome.joined(classifyingWith: removed)
    }

    private func inTemporaryDirectory<Value, Failure: Error>(
        prefix: String?, _ body: (URL) async throws(Failure) -> Value
    ) async throws(FileError) -> (outcome: Result<Value, Failure>, removed: FileError?) {
        let directory = appending(component: [prefix, UUID().uuidString].compactMap(\.self).joined(separator: "-"), directoryHint: .isDirectory)
        try createDirectory()
        let path = try directory.localPath
        try FileError.catching(at: path) { try path.makeDirectory(permissions: .ownerReadWriteExecute) }
        let outcome = await Result { () async throws(Failure) in try await body(directory) }
        return (outcome, FileError.failure { () throws(FileError) in _ = try directory.remove() })
    }
}

struct StagedFile {
    let destination: FilePath
    let directory: FileDescriptor
    private let parent: Stat.Identity
    let name = FilePath(".\(UUID().uuidString).tmp")

    var path: FilePath { destination.removingLastComponent().pushing(name) }

    static func write(
        to destination: FilePath, in identity: Stat.Identity?, access: FileDescriptor.AccessMode = .search, synchronizeDirectory: (FileDescriptor) throws(Errno) -> Void = { _ in },
        committed: (Errno) -> FileError, _ write: (Self) throws(FileError) -> Stat
    ) throws(FileError) -> (status: Stat, warning: FileError?) {
        let folder = destination.removingLastComponent()
        let owner = try FileError.catching(at: folder) { OwnedFileDescriptor(try FileDescriptor.open(folder, relativeTo: .workingDirectory, access, options: [.directory, .noFollow, .closeOnExec])) }
        let directory = owner.descriptor
        let installed = Result { () throws(FileError) in
            let opened = try FileError.catching(at: folder) { try directory.stat().identity }
            try FileError.require(opened == identity, .system(.resourceBusy, at: folder))
            return try write(Self(destination: destination, directory: directory, parent: opened))
        }
        switch installed {
        case .failure(let failure): throw failure.adding([owner.close(at: folder)])
        case .success(let version):
            let warning = Errno.failure { () throws(Errno) in try synchronizeDirectory(directory) }.map(committed)
            do throws(Errno) { try owner.close() } catch { return (version, FileError([warning, committed(error)])) }
            return (version, warning)
        }
    }

    func create(_ mode: FileDescriptor.AccessMode) throws(Errno) -> OwnedFileDescriptor {
        let options: FileDescriptor.OpenOptions = [.create, .exclusiveCreate, .closeOnExec]
        return OwnedFileDescriptor(try FileDescriptor.open(name, relativeTo: directory, mode, options: options, permissions: .ownerReadWrite))
    }

    func discard(_ version: Stat) -> FileError? {
        FileError.failure { () throws(FileError) in
            try FileError.catching(at: path) {
                let owned = try name.status(followingLinks: false, relativeTo: directory)?.identity == version.identity ? name : nil
                try owned?.unlink(relativeTo: directory)
            }
        }
    }

    func publish(
        _ owner: consuming OwnedFileDescriptor, after failure: FileError?, synchronize: (FileDescriptor) throws(Errno) -> Void, _ commit: (Stat) throws(FileError) -> Void
    ) throws(FileError) -> Stat {
        let file = owner.descriptor
        let status = Result { () throws(Errno) in try file.stat() }.mapError { FileError.system($0, at: path) }
        let prepared = Result { () throws(FileError) in
            try FileError([failure, status.failure])?.raise()
            try FileError.catching(at: path) { try synchronize(file) }
            return try status.get()
        }
        do throws(FileError) {
            let version = try prepared.joined(with: owner.close(at: path))
            try commit(version)
            return version
        } catch { throw error.adding([status.success.flatMap(discard)]) }
    }

    func rename(_ version: Stat, replacing occupant: Stat?, using rename: ((FilePath, FilePath, FileDescriptor, FilePath.RenameOptions) throws(Errno) -> Void)? = nil) throws(Errno) {
        let target = FilePath(root: nil, destination.components.suffix(1))
        try Errno.require(destination.removingLastComponent().status(followingLinks: false)?.identity == parent, .resourceBusy)
        let staged = try name.status(followingLinks: false, relativeTo: directory)
        try Errno.require(staged?.contentVersion == version.contentVersion, .resourceBusy)
        let entry = try target.status(followingLinks: false, relativeTo: directory)
        try Errno.require(entry?.contentVersion == occupant, occupant == nil ? .fileExists : .resourceBusy)
        let options: FilePath.RenameOptions = occupant == nil ? .exclusive : []
        switch rename {
        case let rename?: try rename(name, target, directory, options)
        case nil: try name.rename(to: target, relativeTo: directory, options: options)
        }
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
