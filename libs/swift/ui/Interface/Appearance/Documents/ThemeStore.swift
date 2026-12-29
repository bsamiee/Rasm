internal import AsyncAlgorithms
internal import CasePathsCore
public import Concurrency
internal import Dispatch
internal import Encoding
public import Files
public import Foundation
internal import Logging
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public actor ThemeStore {
    public struct Entry: Equatable, Sendable {
        public let document: ThemeDocument
        public let file: URL
        fileprivate let contents: Data

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.file == rhs.file && lhs.contents == rhs.contents }
    }

    enum Change: Sendable {
        case save(ThemeDocument, replacing: Entry? = nil)
        case trash(Entry)
        case restore(Entry, replacing: Entry? = nil)
    }

    fileprivate enum Revision: Equatable, Sendable {
        case data(Data)
        case unreadable(Stat?)
    }

    public struct Catalog: Sendable {
        public struct Issue: Identifiable, Sendable {
            public let file: URL
            public let error: InterfaceError

            public var id: URL { file }
        }

        public let entries: [UUID: Entry]
        public let resolutions: [UUID: Result<ThemeDocument.Resolved, InterfaceError>]
        public let issues: [Issue]
        fileprivate let contents: [URL: Revision]

        public init(reading directory: URL) throws(InterfaceError) {
            let listed = try InterfaceError.filing(directory) { try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) } }
            let names = (listed ?? []).lazy.filter { file in !file.lastPathComponent.hasPrefix(".") && UTType(filenameExtension: file.pathExtension)?.conforms(to: .json) == true }.map(
                \.lastPathComponent
            ).sorted()
            let reads = names.map { name in
                let file = directory.appending(component: name)
                return (file: file, data: Result { () throws(InterfaceError) in try ThemeDocument.data(at: file) })
            }
            let documents = reads.map { file, data in
                let entry = data.flatMap { contents in Result { () throws(InterfaceError) in Entry(document: try ThemeDocument(contents, from: file), file: file, contents: contents) } }
                return (file: file, entry: entry)
            }
            let saved = documents.compactMap { _, entry in entry[case: \.success] }
            let entries = Dictionary(grouping: saved, by: \.document.id).compactMapValues { matches in matches.count == 1 ? matches.first : nil }
            var memo: [UUID: Result<ThemeDocument.Resolved, InterfaceError>] = [:]
            let resolved = saved.map { entry -> (UUID, Result<ThemeDocument.Resolved, InterfaceError>) in
                let id = entry.document.id
                return switch entries[id] {
                case let only?: (id, only.document.resolve(lookingUp: { id in entries[id]?.document }, memo: &memo))
                case nil: (id, .failure(.duplicateDocument(id)))
                }
            }
            let resolutions = Dictionary(resolved) { first, _ in first }
            self.entries = entries
            self.resolutions = resolutions
            issues = documents.compactMap { file, entry in
                let theme = entry.flatMap { entry in resolutions[entry.document.id] ?? .failure(.staleDocument(entry.document.id)) }
                return theme[case: \.failure].map { error in Issue(file: file, error: error) }
            }
            contents = Dictionary(
                uniqueKeysWithValues: reads.map { file, data in
                    let revision = data[case: \.success].map(Revision.data) ?? .unreadable(try? file.status(followingLinks: false))
                    return (file, revision)
                })
        }

        public func copy(of document: ThemeDocument) -> ThemeDocument {
            let names = Set(entries.values.map(\.document.name))
            let name = (2...).lazy.map { index in "\(document.name) \(index)" }.first { name in !names.contains(name) }
            return document.duplicate(name: name ?? document.name)
        }

        public var themes: [UUID: ThemeDocument.Resolved] { resolutions.compactMapValues { resolution in resolution[case: \.success] } }
    }

    private static let logger = Logger(label: String(reflecting: ThemeStore.self))

    public let directory: URL
    private let versionLimit: Int
    private let watcherLatency: Duration
    private let discard: @Sendable (URL) throws(FileError) -> Void
    private let fileExecutor = DispatchSerialQueue(label: String(reflecting: ThemeStore.self))
    private var broadcast = ThrowingStream<Catalog, InterfaceError>.Broadcast()
    private var published: [URL: Revision] = [:]

    public init(
        directory: URL, versionLimit: Int = 20, watcherLatency: Duration = .milliseconds(150),
        discard: @escaping @Sendable (URL) throws(FileError) -> Void = { file throws(FileError) in _ = try file.trash() }
    ) {
        self.directory = directory.resolvingSymlinksInPath()
        self.versionLimit = max(0, versionLimit)
        self.watcherLatency = max(.zero, watcherLatency)
        self.discard = discard
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe fileExecutor.asUnownedSerialExecutor() }

    // --- [READING]

    @discardableResult public func read() throws(InterfaceError) -> Catalog {
        let catalog = try Catalog(reading: directory)
        switch exchange(&published, with: catalog.contents) {
        case catalog.contents: break
        default: broadcast.yield(catalog)
        }
        return catalog
    }

    public func versions(of entry: Entry) -> [(date: Date?, document: ThemeDocument)] {
        Self.versions(of: entry.file).compactMap { version in
            Result { () throws(InterfaceError) in try ThemeDocument(contentsOf: version.url) }[case: \.success].map { document in (date: version.modificationDate, document: document) }
        }
    }

    private static func versions(of file: URL) -> [NSFileVersion] {
        (NSFileVersion.otherVersionsOfItem(at: file) ?? []).sorted { lhs, rhs in (lhs.modificationDate ?? .distantPast) > (rhs.modificationDate ?? .distantPast) }
    }

    // --- [WRITING]

    func apply(_ change: Change) throws(InterfaceError) -> Change {
        func inverse(_ saved: Entry, replacing previous: Entry?) -> Change { previous.map { .restore($0, replacing: saved) } ?? .trash(saved) }
        switch change {
        case .save(let document, let entry): return inverse(try save(document, replacing: entry), replacing: entry)
        case .restore(let original, let entry): return inverse(try save(original.document, replacing: entry, at: original.file, contents: original.contents), replacing: entry)
        case .trash(let entry):
            try trash(entry)
            return .restore(entry)
        }
    }

    @discardableResult public func save(_ document: ThemeDocument, replacing entry: Entry? = nil) throws(InterfaceError) -> Entry {
        try save(document, replacing: entry, at: entry?.file ?? unusedFile)
    }

    private func save(_ document: ThemeDocument, replacing entry: Entry?, at file: URL, contents: Data? = nil) throws(InterfaceError) -> Entry {
        let id = document.id
        return try writing(file) { () throws(InterfaceError) in
            let catalog = try read()
            switch (entry, catalog.entries[id]) {
            case (let entry?, _) where entry.document.id != id: throw .mismatchedReplacement(original: entry.document.id, replacement: id)
            case (let entry?, let current) where entry.file != file || entry != current: throw .staleDocument(id)
            case (let entry?, _) where entry.document == document && contents == nil: return entry
            case (nil, _) where catalog.resolutions[id] != nil: throw .duplicateDocument(id)
            case (nil, _) where catalog.contents.keys.contains(file): throw .staleFile(file)
            case (_, _): return try write(document, to: file, in: catalog, contents: contents)
            }
        }
    }

    @discardableResult public func add(_ document: ThemeDocument) throws(InterfaceError) -> Entry {
        let file = unusedFile
        return try writing(file) { () throws(InterfaceError) in
            let catalog = try read()
            return try write(catalog.resolutions[document.id] == nil ? document : catalog.copy(of: document), to: file, in: catalog)
        }
    }

    @discardableResult public func add(contentsOf files: [URL]) throws(InterfaceError) -> [Entry] {
        try files.mapCollectingErrors { file throws(InterfaceError) in
            let document = try [file].withSecurityScope { () throws(InterfaceError) in try ThemeDocument(contentsOf: file) }
            return try add(document)
        }
    }

    public func trash(_ file: URL) throws(InterfaceError) { try trash(file, stale: .staleFile(file)) }

    public func trash(_ entry: Entry) throws(InterfaceError) {
        let id = entry.document.id
        try trash(entry.file, stale: .staleDocument(id)) { catalog, _ in catalog.entries[id] == entry }
    }

    func trash(_ issue: Catalog.Issue, from snapshot: Catalog) throws(InterfaceError) {
        try trash(issue.file, stale: .staleFile(issue.file)) { catalog, revision in
            revision != .unreadable(nil) && revision == snapshot.contents[issue.file] && catalog.issues.contains { $0.file == issue.file && $0.error.reason == issue.error.reason }
        }
    }

    private func trash(_ file: URL, stale: InterfaceError, matching: (Catalog, Revision) -> Bool = { _, _ in true }) throws(InterfaceError) {
        try writing(file, options: .forDeleting) { () throws(InterfaceError) -> Void in
            let catalog = try read()
            switch catalog.contents[file] {
            case let revision? where matching(catalog, revision):
                try InterfaceError.catching(discard(file)) { failure in .file(file, failure) }
                try read()
            default: throw stale
            }
        }
    }

    private var unusedFile: URL { directory.appending(component: UUID().uuidString).appendingPathExtension(for: .json) }

    private func write(_ document: ThemeDocument, to file: URL, in catalog: Catalog, contents: Data? = nil) throws(InterfaceError) -> Entry {
        _ = try document.resolve { id in catalog.entries[id]?.document }
        let data =
            switch contents {
            case let bytes?: bytes
            case nil: try document.encoded()
            }
        let isStored = catalog.contents.keys.contains(file)
        try InterfaceError.filing(file) { try isStored ? replace(file, with: data) : data.write(to: file, options: .withoutOverwriting) }
        return switch try read().entries[document.id] {
        case let saved? where saved.file == file && saved.contents == data: saved
        default: throw .staleDocument(document.id)
        }
    }

    private func replace(_ file: URL, with data: Data) throws(any Error) {
        let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { _ = Result { try FileManager.default.removeItem(at: staging) } }
        let staged = staging.appending(component: file.lastPathComponent)
        try data.write(to: staged)
        keepVersion(of: file)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: staged)
    }

    private func keepVersion(of file: URL) {
        let kept = Result {
            _ = try NSFileVersion.addOfItem(at: file, withContentsOf: file)
            try Self.versions(of: file).dropFirst(versionLimit).forEach { version in try version.remove() }
        }
        switch kept {
        case .success: break
        case .failure(let error): Self.logger.warning("Kept no earlier version of a theme", metadata: ["error": "\(error.localizedDescription)"])
        }
    }

    private func writing<Value>(_ file: URL, options: NSFileCoordinator.WritingOptions = [], _ body: () throws(InterfaceError) -> Value) throws(InterfaceError) -> Value {
        try InterfaceError.filing(directory) { try directory.createDirectory() }
        var refusal: NSError?
        var outcome: Result<Value, InterfaceError>?
        unsafe NSFileCoordinator().coordinate(writingItemAt: directory, options: [], writingItemAt: file, options: options, error: &refusal) { _, _ in
            outcome = Result { () throws(InterfaceError) in try body() }
        }
        return try (outcome ?? .failure(.coordination(directory: directory, file: file, cause: refusal))).get()
    }

    // --- [OBSERVATION]

    public func updates() throws(InterfaceError) -> ThrowingStream<Catalog, InterfaceError> {
        try broadcast.stream(initial: [read()], bufferingPolicy: .bufferingNewest(1)) { () throws(InterfaceError) in try self.startWatching() }
    }

    private func startWatching() throws(InterfaceError) -> @Sendable () -> Void {
        let (directory, latency) = (directory, watcherLatency)
        try InterfaceError.filing(directory) { try directory.createDirectory() }
        let task = Task { [weak store = self] in
            do throws(InterfaceError) {
                try await FileEvent.events(of: [directory], latency: latency).mapError { failure in InterfaceError.file(directory, failure) }.forEach { _ throws(InterfaceError) in
                    _ = try await (Task.isCancelled ? nil : store)?.read()
                }
                await store?.finishUpdates()
            } catch { await store?.finishUpdates(throwing: error) }
        }
        return { task.cancel() }
    }

    private func finishUpdates(throwing failure: InterfaceError? = nil) {
        let ended = Task.isCancelled ? nil : exchange(&broadcast, with: .init())
        ended?.finish(throwing: failure)
    }
}
