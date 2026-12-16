internal import CasePaths
internal import Concurrency
internal import CryptoKit
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import HashTreeCollections
internal import Logging
internal import System
internal import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

public actor ThemeStore {
    // --- [CATALOG]

    fileprivate struct Revision: Equatable, Sendable {
        let metadata: Stat
        let digest: SHA256.Digest?
    }

    public struct SavedDocument: Sendable {
        public let document: ThemeDocument
        public let file: URL
        fileprivate let storeID: UUID
        fileprivate let revision: Revision

        fileprivate func issue(_ error: InterfaceError) -> Catalog.Issue { Catalog.Issue(file: file, error: error, storeID: storeID, revision: revision) }
    }

    public struct Catalog: Sendable {
        public struct Issue: Sendable {
            public let file: URL
            public let error: InterfaceError
            fileprivate let storeID: UUID
            fileprivate let revision: Revision?
        }

        public let resolutions: [UUID: Result<ThemeDocument.Resolved, InterfaceError>]
        public let issues: [Issue]
        public let entries: [UUID: SavedDocument]
        fileprivate let fileCounts: [UUID: Int]

        public var themes: [UUID: ThemeDocument.Resolved] { resolutions.compactMapValues { $0[case: \.success] } }
    }

    @CasePathable fileprivate enum IndexedFile {
        case saved(SavedDocument)
        case issue(Catalog.Issue, status: Result<Stat, Errno>)

        var issue: Catalog.Issue? {
            switch self {
            case .saved: nil
            case .issue(let issue, _): issue
            }
        }

        var revision: Revision? {
            switch self {
            case .saved(let entry): entry.revision
            case .issue(let issue, _): issue.revision
            }
        }

        func document() throws(InterfaceError) -> ThemeDocument {
            switch self {
            case .saved(let entry): entry.document
            case .issue(let issue, _): throw issue.error
            }
        }

        func matches(_ previous: Self?) -> Bool {
            switch (self, previous) {
            case (.saved(let entry), .saved(let old)): entry.revision == old.revision
            case (.issue(let issue, let status), .issue(let old, let oldStatus)) where status == oldStatus && issue.revision == old.revision:
                switch (issue.error.reason, old.error.reason) {
                case (.file(_, let cause), .file(_, let prev)): cause as NSError == prev as NSError
                case (.oversizedFile(_, let size), .oversizedFile(_, let prev)): size == prev
                case (.decoding, .decoding), (.notRegularFile, .notRegularFile), (.staleFile, .staleFile): true
                default: false
                }
            default: false
            }
        }
    }

    // --- [DIRECTORY]

    private enum Scan {
        case directory(reloadBytes: Bool)
        case files(Set<URL>)
    }

    private enum StagingCleanup {
        case onlyIfEmpty
        case includingContents
    }

    private static let logger = Logger(label: String(reflecting: ThemeStore.self))

    public let directory: URL
    private let watcherLatency: Duration
    private let moveToTrash: @Sendable (URL) throws(FileError) -> Void
    private let identity = UUID()
    private let fileExecutor = DispatchSerialQueue(label: String(reflecting: ThemeStore.self))
    private var broadcast = Broadcast<Result<Catalog, InterfaceError>>()
    private var indexedFiles: TreeDictionary<URL, IndexedFile> = [:]
    private var catalog = Catalog(resolutions: [:], issues: [], entries: [:], fileCounts: [:])

    public init(directory: URL, watcherLatency: Duration = .milliseconds(150)) { self.init(directory: directory, watcherLatency: watcherLatency) { file throws(FileError) in _ = try file.trash() } }

    init(directory: URL, watcherLatency: Duration = .milliseconds(150), moveToTrash: @escaping @Sendable (URL) throws(FileError) -> Void) {
        self.directory = directory.resolvingSymlinksInPath()
        self.watcherLatency = watcherLatency > .zero ? watcherLatency : .milliseconds(150)
        self.moveToTrash = moveToTrash
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe fileExecutor.asUnownedSerialExecutor() }

    // --- [OPERATIONS]

    public func read() throws(InterfaceError) -> Catalog { try reconcile(in: directory) }

    @discardableResult public func create(_ document: ThemeDocument) throws(InterfaceError) -> SavedDocument {
        try coordinateWrite { directory, _ throws(InterfaceError) in
            let catalog = try reconcile(in: directory)
            switch catalog.fileCounts[document.id] {
            case .some: throw .init(.duplicateDocument(document.id))
            case nil: break
            }
            _ = try document.resolve { id in catalog.entries[id]?.document }
            let file = try publish(id: document.id, data: document.encoded(), in: directory)
            return try refreshed(document.id, at: file, in: directory)
        }
    }

    @discardableResult public func update(_ document: ThemeDocument, replacing original: SavedDocument) throws(InterfaceError) -> SavedDocument {
        let id = document.id
        switch (id == original.document.id, identity == original.storeID) {
        case (false, _): throw .init(.mismatchedReplacement(original: original.document.id, replacement: id))
        case (true, false): throw .init(.staleDocument(id))
        case (true, true): break
        }
        return try coordinateChange(to: original.file) { directory, file throws(InterfaceError) in
            let catalog = try reconcile(in: directory)
            try validate(original, at: file, in: catalog)
            switch document {
            case original.document: return original
            default:
                _ = try document.resolve { parentID in catalog.entries[parentID]?.document }
                let staged = try Self.stage(document.encoded(), near: file, named: file.lastPathComponent)
                let outcome = Result { () throws(InterfaceError) in
                    try validate(original, at: file, in: catalog)
                    try InterfaceError.filing(file) { _ = try FileManager.default.replaceItemAt(file, withItemAt: staged.file) }
                }
                switch outcome {
                case .success: Self.discardStaging(staged.directory, cleanup: .onlyIfEmpty)
                case .failure(let error):
                    let cleanup: StagingCleanup = Self.revision(of: file) == .success(original.revision.metadata) ? .includingContents : .onlyIfEmpty
                    Self.discardStaging(staged.directory, cleanup: cleanup)
                    throw error
                }
                return try refreshed(id, at: file, in: directory)
            }
        }
    }

    public func trash(_ entry: SavedDocument) throws(InterfaceError) {
        try coordinateChange(to: entry.file, options: .forDeleting) { directory, file throws(InterfaceError) -> Void in
            let catalog = try reconcile(in: directory)
            try validate(entry, at: file, in: catalog)
            try InterfaceError.catching(as: { failure in .file(file, failure) }, { () throws(FileError) in try moveToTrash(file) })
            _ = try reconcile(in: directory)
        }
    }

    public func trash(_ issue: Catalog.Issue) throws(InterfaceError) {
        switch (identity == issue.storeID, issue.revision) {
        case (true, let revision?) where revision.metadata.type == .regular:
            try coordinateChange(to: issue.file, options: .forDeleting) { directory, file throws(InterfaceError) -> Void in
                let catalog = try reconcile(in: directory, .directory(reloadBytes: true))
                let matchingIssue = catalog.issues.first { current in current.file.filePath == file.filePath && current.revision == revision }
                switch (matchingIssue, Self.revision(of: file)) {
                case (.some, .success(revision.metadata)):
                    try InterfaceError.catching(as: { failure in .file(file, failure) }, { () throws(FileError) in try moveToTrash(file) })
                    _ = try reconcile(in: directory)
                default: throw .init(.staleFile(file))
                }
            }
        default: throw .init(.staleFile(issue.file))
        }
    }

    @discardableResult public func importDocument(from file: URL) throws(InterfaceError) -> URL {
        let scoped = file.startAccessingSecurityScopedResource() ? file : nil
        defer { scoped?.stopAccessingSecurityScopedResource() }
        let original = try Self.readBytes(file).data
        let document = try Self.decode(original, from: file)
        return try coordinateWrite { directory, _ throws(InterfaceError) -> URL in
            let initialCatalog = try reconcile(in: directory)
            _ = try document.resolve { parentID in initialCatalog.entries[parentID]?.document }
            func publishCopy(in currentCatalog: Catalog) throws(InterfaceError) -> URL {
                let names = Set(currentCatalog.entries.values.lazy.map(\.document.name))
                let suffix = (2...).first { index in !names.contains("\(document.name) \(index)") } ?? 2
                let copy = document.duplicate(name: "\(document.name) \(suffix)")
                _ = try copy.resolve { parentID in currentCatalog.entries[parentID]?.document }
                let published = try publish(id: copy.id, data: copy.encoded(), in: directory)
                _ = try reconcile(in: directory)
                return published
            }
            switch initialCatalog.fileCounts[document.id] {
            case .some: return try publishCopy(in: initialCatalog)
            case nil:
                do throws(InterfaceError) {
                    let published = try publish(id: document.id, data: original, in: directory)
                    _ = try reconcile(in: directory)
                    return published
                } catch {
                    switch error.reason {
                    case .duplicateDocument(document.id): return try publishCopy(in: try reconcile(in: directory))
                    default: throw error
                    }
                }
            }
        }
    }

    // --- [OBSERVATION]

    public func updates() throws(InterfaceError) -> AsyncStream<Result<Catalog, InterfaceError>> {
        try broadcast.stream(initial: [.success(read())], bufferingPolicy: .bufferingNewest(2)) { () throws(InterfaceError) in try startWatcher() }
    }

    private func startWatcher() throws(InterfaceError) -> @Sendable () -> Void {
        let parent = directory.deletingLastPathComponent()
        try InterfaceError.filing(parent) { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
        let latency = watcherLatency
        let task = Task { [weak store = self] in
            let stopped = await FileEvent.events(of: [parent], latency: latency).first { delivery in await store?.processDelivery(delivery, parent: parent) != true }
            switch stopped {
            case nil: await store?.finishUpdates()
            case .some: break
            }
        }
        return { task.cancel() }
    }

    private func processDelivery(_ delivery: Result<FileEvent.Delivery, FileError>, parent: URL) -> Bool {
        let outcome =
            Task.isCancelled
            ? nil
            : Result { () throws(InterfaceError) in
                let event = try delivery.mapError { failure in InterfaceError(.file(parent, failure)) }.get()
                try receive(event)
            }
        switch outcome {
        case .success: return true
        case .failure(let error):
            finishUpdates(throwing: error)
            return false
        case nil: return false
        }
    }

    private func receive(_ delivery: FileEvent.Delivery) throws(InterfaceError) {
        switch delivery {
        case .fresh, .resumed: _ = try reconcile(in: directory, .directory(reloadBytes: true))
        case .events(let events, _):
            let lostHistory: FileEvent.Flags = [.userDropped, .kernelDropped, .eventIdsWrapped, .mount, .unmount]
            let rootChanges: FileEvent.Flags = [.itemCreated, .itemRemoved, .itemRenamed]
            let targetDirectoryPath = directory.filePath
            let rootEvents = events.filter { event in event.url.filePath == targetDirectoryPath }
            let reload = events.contains { event in event.mustScanSubDirs || !event.flags.isDisjoint(with: lostHistory) } || rootEvents.contains { event in !event.flags.isDisjoint(with: rootChanges) }
            let files = Set(events.lazy.map(\.url.standardizedFileURL).filter { url in Self.contains(url, in: self.directory) })
            let scan: Scan? =
                switch (reload, files.isEmpty, rootEvents.isEmpty) {
                case (true, _, _): .directory(reloadBytes: true)
                case (false, false, _): .files(files)
                case (false, true, false): .directory(reloadBytes: false)
                case (false, true, true): nil
                }
            switch scan {
            case let scan?: _ = try reconcile(in: directory, scan)
            case nil: break
            }
        }
    }

    private func finishUpdates(throwing error: InterfaceError? = nil) {
        switch Result(catching: Task.checkCancellation) {
        case .failure: break
        case .success:
            switch error {
            case let error?: broadcast.yield(.failure(error))
            case nil: break
            }
            broadcast = Broadcast()
        }
    }

    // --- [RECONCILIATION]

    private func reconcile(in directory: URL, _ scan: Scan = .directory(reloadBytes: false)) throws(InterfaceError) -> Catalog {
        try validateDirectory(directory)
        let updated: TreeDictionary<URL, IndexedFile>
        switch scan {
        case .directory(let reloadBytes):
            let files = try Self.themeFiles(in: directory)
            updated = TreeDictionary(uniqueKeysWithValues: files.map { file in (file, index(file, at: Self.revision(of: file), previous: indexedFiles[file], reloadBytes: reloadBytes)) })
        case .files(let files):
            let statuses = files.map { file in (file: file, status: Self.revision(of: file)) }
            let inaccessible = statuses.first { entry in entry.status[case: \.failure].map { $0 != .noSuchFileOrDirectory } ?? false }
            switch inaccessible {
            case .some: return try reconcile(in: directory, .directory(reloadBytes: true))
            case nil:
                updated = statuses.reduce(into: indexedFiles) { indexed, entry in
                    indexed[entry.file] = entry.status[case: \.success].map { _ in index(entry.file, at: entry.status, previous: indexed[entry.file], reloadBytes: true) }
                }
            }
        }
        switch (updated.count, updated.first { file, entry in !entry.matches(indexedFiles[file]) }) {
        case (indexedFiles.count, nil): break
        default: install(updated)
        }
        return catalog
    }

    private func refreshed(_ id: UUID, at file: URL, in directory: URL) throws(InterfaceError) -> SavedDocument {
        let entry = try reconcile(in: directory, .files([file])).entries[id]
        return switch entry {
        case let saved? where saved.file.filePath == file.filePath: saved
        default: throw .init(.staleDocument(id))
        }
    }

    private func install(_ files: TreeDictionary<URL, IndexedFile>) {
        indexedFiles = files
        let savedDocuments = files.values.compactMap { file in file[case: \.saved] }
        let fileIssues = files.values.compactMap(\.issue)
        let candidates = Dictionary(grouping: savedDocuments, by: \.document.id)
        let unique = candidates.compactMapValues { matches in matches.count == 1 ? matches.first : nil }
        let duplicateResults: [UUID: Result<ThemeDocument.Resolved, InterfaceError>] = Dictionary(
            uniqueKeysWithValues: candidates.lazy.filter { $0.value.count > 1 }.map { id, _ in (id, .failure(.init(.duplicateDocument(id)))) })
        var memo: [UUID: Result<ThemeDocument.Resolved, InterfaceError>] = [:]
        let resolutions = unique.values.sorted(using: KeyPathComparator(\.file.lastPathComponent)).reduce(into: duplicateResults) { results, source in
            results[source.document.id] = source.document.resolve(lookingUp: { id in unique[id]?.document }, memo: &memo)
        }
        let resolutionIssues = candidates.flatMap { id, entries in resolutions[id]?[case: \.failure].map { error in entries.map { $0.issue(error) } } ?? [] }
        let allIssues = (fileIssues + resolutionIssues).sorted(using: KeyPathComparator(\.file.lastPathComponent))
        catalog = Catalog(resolutions: resolutions, issues: allIssues, entries: unique, fileCounts: candidates.mapValues(\.count))
        broadcast.yield(.success(catalog))
    }

    private func index(_ file: URL, at status: Result<Stat, Errno>, previous: IndexedFile?, reloadBytes: Bool) -> IndexedFile {
        enum ReadSample {
            case unchanged(IndexedFile)
            case loaded(metadata: Stat, data: Data)
        }
        let readResult = Result { () throws(InterfaceError) -> ReadSample in
            let metadata = try status.mapError { code in InterfaceError(.system(code, at: file)) }.get()
            return try Self.withReader(file) { descriptor, opened throws(InterfaceError) in
                switch (opened == metadata, reloadBytes, previous) {
                case (false, _, _): throw InterfaceError(.staleFile(file))
                case (true, false, let previous?) where previous.revision?.metadata == opened: .unchanged(previous)
                case (true, _, _): .loaded(metadata: opened, data: try Self.readBytes(file, from: descriptor, at: opened))
                }
            }
        }
        switch readResult {
        case .success(.unchanged(let entry)): return entry
        case .success(.loaded(let metadata, let data)):
            let revision = Revision(metadata: metadata, digest: SHA256.hash(data: data))
            switch previous {
            case let previous? where previous.revision == revision: return previous
            default:
                let decoded = Result { () throws(InterfaceError) in
                    switch previous {
                    case let previous? where previous.revision?.digest == revision.digest: try previous.document()
                    default: try Self.decode(data, from: file)
                    }
                }
                return switch decoded {
                case .success(let document): .saved(SavedDocument(document: document, file: file, storeID: identity, revision: revision))
                case .failure(let error): .issue(Catalog.Issue(file: file, error: error, storeID: identity, revision: revision), status: status)
                }
            }
        case .failure(let error):
            let revision: Revision? =
                switch (error.reason, status) {
                case (.oversizedFile, .success(let metadata)) where metadata.size > ThemeDocument.maximumDocumentBytes: Revision(metadata: metadata, digest: nil)
                default: nil
                }
            return .issue(Catalog.Issue(file: file, error: error, storeID: identity, revision: revision), status: status)
        }
    }

    // --- [FILES]

    private func coordinateChange<Value>(to candidate: URL, options: NSFileCoordinator.WritingOptions = [], _ operation: (URL, URL) throws(InterfaceError) -> Value) throws(InterfaceError) -> Value {
        try coordinateWrite(file: candidate, options: options) { directory, file throws(InterfaceError) in
            switch file {
            case let file? where file.filePath == candidate.filePath && Self.contains(file, in: directory): try operation(directory, file)
            default: throw .init(.staleFile(candidate))
            }
        }
    }

    private func coordinateWrite<Value>(file: URL? = nil, options: NSFileCoordinator.WritingOptions = [], _ operation: (URL, URL?) throws(InterfaceError) -> Value) throws(InterfaceError) -> Value {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var outcome: Result<Value, InterfaceError>?
        switch file {
        case let file?:
            unsafe coordinator.coordinate(writingItemAt: directory, options: [], writingItemAt: file, options: options, error: &coordinationError) { directory, file in
                outcome = Result { () throws(InterfaceError) in try operation(directory, file) }
            }
        case nil: unsafe coordinator.coordinate(writingItemAt: directory, error: &coordinationError) { directory in outcome = Result { () throws(InterfaceError) in try operation(directory, nil) } }
        }
        return try (outcome ?? .failure(.init(.coordination(directory: directory, file: file, cause: coordinationError)))).get()
    }

    private func validateDirectory(_ directory: URL) throws(InterfaceError) {
        switch FilePath(directory.resolvingSymlinksInPath()) {
        case self.directory.filePath: break
        default: throw .init(.invalidDirectory(directory))
        }
    }

    private static func themeFiles(in directory: URL) throws(InterfaceError) -> [URL] {
        let entries = try InterfaceError.filing(directory) {
            try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) }
        }
        return Array((entries ?? []).lazy.filter(Self.isThemeFile).map(\.standardizedFileURL))
    }

    private static func revision(of file: URL) -> Result<Stat, Errno> { Result { () throws(Errno) -> Stat in normalized(try file.filePath.stat(followTargetSymlink: false)) } }

    private static func normalized(_ metadata: Stat) -> Stat {
        var revision = metadata
        revision.st_atim = metadata.st_mtim
        return revision
    }

    private func validate(_ entry: SavedDocument, at file: URL, in catalog: Catalog) throws(InterfaceError) {
        let id = entry.document.id
        switch (catalog.entries[id], Self.revision(of: file)) {
        case (let saved?, .success(entry.revision.metadata)) where identity == entry.storeID && saved.file.filePath == file.filePath: break
        default: throw .init(.staleDocument(id))
        }
        let sample = try Self.readBytes(file)
        switch (sample.revision, Self.revision(of: file), entry.revision.digest) {
        case (entry.revision.metadata, .success(sample.revision), let digest?) where SHA256.hash(data: sample.data) == digest: break
        default: throw .init(.staleDocument(id))
        }
    }

    private func publish(id: UUID, data: Data, in directory: URL) throws(InterfaceError) -> URL {
        try InterfaceError.filing(directory) { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let stem = id.uuidString
        let staged = try Self.stage(data, near: directory, named: stem)
        defer { Self.discardStaging(staged.directory) }
        let outcome = (1...).lazy.compactMap { index -> Result<URL, InterfaceError>? in
            let name = index == 1 ? stem : "\(stem)-\(index)"
            let file = directory.appending(component: name).appendingPathExtension(for: .json)
            switch Result(catching: { () throws(Errno) in try staged.file.filePath.rename(to: file.filePath, options: .exclusive) }) {
            case .success: return .success(file)
            case .failure(.fileExists):
                let existing = Result { () throws(InterfaceError) in try Self.decode(Self.readBytes(file).data, from: file) }
                return existing[case: \.success]?.id == id ? .failure(.init(.duplicateDocument(id))) : nil
            case .failure(let code): return .failure(InterfaceError(.system(code, at: file)))
            }
        }.first { _ in true }
        return try (outcome ?? .failure(InterfaceError(.system(.fileExists, at: directory)))).get()
    }

    private static func stage(_ data: Data, near destination: URL, named name: String) throws(InterfaceError) -> (directory: URL, file: URL) {
        let directory = try InterfaceError.filing(destination) { try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true) }
        let file = directory.appending(component: name)
        switch Result(catching: { () throws(InterfaceError) in try InterfaceError.filing(file) { try data.write(to: file, options: .withoutOverwriting) } }) {
        case .success: return (directory, file)
        case .failure(let error):
            discardStaging(directory)
            throw error
        }
    }

    private static func discardStaging(_ directory: URL, cleanup: StagingCleanup = .includingContents) {
        let outcome = Result { () throws(InterfaceError) in
            switch cleanup {
            case .onlyIfEmpty:
                let status = unsafe directory.filePath.withPlatformString { path in unsafe rmdir(path) }
                switch status == 0 ? nil : Errno(rawValue: errno) {
                case nil, .noSuchFileOrDirectory: ()
                case let failure?: throw InterfaceError(.system(failure, at: directory))
                }
            case .includingContents: _ = try InterfaceError.filing(directory) { try directory.ifPresent { try FileManager.default.removeItem(at: directory) } }
            }
        }
        switch outcome {
        case .success: break
        case .failure(let error): logger.warning("Retained theme staging directory", metadata: ["error": "\(error.localizedDescription)"])
        }
    }

    private static func isThemeFile(_ file: URL) -> Bool { !file.lastPathComponent.hasPrefix(".") && UTType(filenameExtension: file.pathExtension)?.conforms(to: .json) == true }

    private static func contains(_ file: URL, in directory: URL) -> Bool { file.isFileURL && file.deletingLastPathComponent().filePath == directory.filePath && isThemeFile(file) }

    private static func withReader<Value>(_ file: URL, _ read: (FileDescriptor, Stat) throws(InterfaceError) -> Value) throws(InterfaceError) -> Value {
        switch FilePath(file) {
        case nil: throw .init(.invalidFileURL(file))
        case let path?:
            let descriptor = try InterfaceError.filing(file) { try FileDescriptor.open(path, .readOnly, options: [.noFollow, .nonBlocking, .closeOnExec]) }
            return try descriptor.closing(
                after: { () throws(InterfaceError) in
                    let info = normalized(try InterfaceError.catching(as: { code in .system(code, at: file) }, { () throws(Errno) in try descriptor.stat() }))
                    return switch info.type {
                    case .regular: try read(descriptor, info)
                    default: throw InterfaceError(.notRegularFile(file))
                    }
                }, mapClose: { code in InterfaceError(.system(code, at: file)) }, combine: { primary, secondary in InterfaceError(.aggregate(AggregateError(first: primary, remaining: [secondary]))) })
        }
    }

    private static func readBytes(_ file: URL) throws(InterfaceError) -> (data: Data, revision: Stat) {
        try withReader(file) { descriptor, info throws(InterfaceError) in (try readBytes(file, from: descriptor, at: info), info) }
    }

    private static func readBytes(_ file: URL, from descriptor: FileDescriptor, at info: Stat) throws(InterfaceError) -> Data {
        let limit = ThemeDocument.maximumDocumentBytes
        switch info.size {
        case ...Int64(limit): ()
        default: throw InterfaceError(.oversizedFile(file, bytes: info.size))
        }
        let capacity = Int(max(0, info.size)) + 1
        let reads = sequence(state: 0) { offset -> Result<Data, Errno>? in
            switch offset {
            case capacity...: return nil
            default:
                let read = Result { () throws(Errno) in try descriptor.readData(fromAbsoluteOffset: Int64(offset), length: capacity - offset) }
                switch read {
                case .success(let data) where data.isEmpty: return nil
                case .success(let data): offset += data.count
                case .failure: offset = capacity
                }
                return read
            }
        }
        let data = Data(try reads.map { read throws(InterfaceError) in try read.mapError { code in InterfaceError(.system(code, at: file)) }.get() }.joined())
        let current = normalized(try InterfaceError.catching(as: { code in .system(code, at: file) }, { () throws(Errno) in try descriptor.stat() }))
        return switch data.count {
        case let count where count > limit: throw InterfaceError(.oversizedFile(file, bytes: Int64(count)))
        case let count where Int64(count) == info.size && current == info: data
        default: throw InterfaceError(.staleFile(file))
        }
    }

    private static func decode(_ data: Data, from file: URL) throws(InterfaceError) -> ThemeDocument { try InterfaceError.decoded(ThemeDocument.self, from: data, at: file) }
}
