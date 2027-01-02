internal import AsyncAlgorithms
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

    public struct Catalog: Sendable {
        public struct Issue: Identifiable, Sendable {
            public let file: URL
            public let error: InterfaceError

            public var id: URL { file }
        }

        public let entries: [UUID: Entry]
        public let resolutions: [UUID: Result<ThemeDocument.Resolved, InterfaceError>]
        public let themes: [UUID: ThemeDocument.Resolved]
        public let issues: [Issue]
        let ordered: [ThemeDocument.Resolved]
        fileprivate let contents: [URL: Revision]

        public init(reading directory: URL, maximumDocumentBytes: Int = ThemeDocument.maximumDocumentBytes) throws(InterfaceError) {
            self = try Self.load(reading: directory, maximumDocumentBytes: max(0, maximumDocumentBytes), reusing: nil).catalog
        }

        fileprivate static func load(reading directory: URL, maximumDocumentBytes: Int, reusing previous: Self?) throws(InterfaceError) -> (catalog: Self, updates: [Self]) {
            let listed = try InterfaceError.filing(directory) { try FileError.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) } }
            let files = (listed ?? []).lazy.filter { file in !file.lastPathComponent.hasPrefix(".") && UTType(filenameExtension: file.pathExtension)?.conforms(to: .json) == true }
            let documents = files.map(\.lastPathComponent).sorted().map { name in
                let file = directory.appending(component: name)
                let data = Result { () throws(InterfaceError) in try ThemeDocument.data(at: file, maximumBytes: maximumDocumentBytes) }
                let revision = data.success.map(Revision.data) ?? .unreadable(try? file.status(followingLinks: false))
                return (file: file, data: data, revision: revision)
            }
            let revisions = Dictionary(uniqueKeysWithValues: documents.lazy.map { ($0.file, $0.revision) })
            let current = previous.flatMap { $0.contents == revisions ? $0 : nil }
            let catalog = current.flatMap { $0.issues.isEmpty ? $0 : nil } ?? Self(documents, revisions: revisions, maximumDocumentBytes: maximumDocumentBytes, reusing: previous)
            return (catalog, current == nil ? [catalog] : [])
        }

        private init(_ documents: [(file: URL, data: Result<Data, InterfaceError>, revision: Revision)], revisions: [URL: Revision], maximumDocumentBytes: Int, reusing previous: Self?) {
            let known = Dictionary(uniqueKeysWithValues: (previous?.entries ?? [:]).values.lazy.map { ($0.file, $0) })
            let decoded = documents.map { file, data, _ in
                let entry = data.flatMap { contents in
                    known[file].flatMap { $0.contents == contents ? .success($0) : nil }
                        ?? Result { () throws(InterfaceError) in Entry(document: try InterfaceError.decoded(ThemeDocument.self, from: contents, at: file), file: file, contents: contents) }
                }
                return (file: file, entry: entry)
            }
            let saved = Dictionary(grouping: decoded.compactMap(\.entry.success), by: \.document.id)
            let entries = saved.compactMapValues { matches in matches.count == 1 ? matches.first : nil }
            var memo: [UUID: Result<ThemeDocument.Resolved, InterfaceError>] = [:]
            let resolutions = saved.mapKeyedValues { id, _ in
                entries[id]?.document.resolve(lookingUp: { id in entries[id]?.document }, memo: &memo).map { theme in
                    var theme = theme
                    theme.maximumDocumentBytes = maximumDocumentBytes
                    return theme
                } ?? .failure(.duplicateDocument(id))
            }
            self.entries = entries
            self.resolutions = resolutions
            themes = resolutions.compactMapValues(\.success)
            ordered = themes.values.sorted(using: [KeyPathComparator(\ThemeDocument.Resolved.document.name, comparator: .localizedStandard), KeyPathComparator(\.document.id.uuidString)])
            issues = decoded.compactMap { file, entry in
                let failure = entry.failure ?? entry.success.flatMap { resolutions[$0.document.id]?.failure }
                return failure.map { Issue(file: file, error: $0) }
            }
            contents = revisions
        }

        public func copy(of document: ThemeDocument) -> ThemeDocument {
            let names = Set(entries.values.map(\.document.name))
            let name = (2...).lazy.map { index in "\(document.name) \(index)" }.first { name in !names.contains(name) }
            return document.duplicate(name: name ?? document.name)
        }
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

    private static let logger = Logger(label: String(reflecting: ThemeStore.self))

    public let directory: URL
    public let maximumDocumentBytes: Int

    private let versionLimit: Int
    private let watcherLatency: Duration
    private let discard: @Sendable (URL) throws(FileError) -> Void
    private let fileExecutor = DispatchSerialQueue(label: String(reflecting: ThemeStore.self))
    private var broadcast = ThrowingStream<Catalog, InterfaceError>.Broadcast()
    private var published: Catalog?

    public init(
        directory: URL, maximumDocumentBytes: Int = ThemeDocument.maximumDocumentBytes, versionLimit: Int = 20, watcherLatency: Duration = .milliseconds(150),
        discard: @escaping @Sendable (URL) throws(FileError) -> Void = { file throws(FileError) in _ = try file.trash() }
    ) {
        self.directory = directory.resolvingSymlinksInPath()
        self.maximumDocumentBytes = max(0, maximumDocumentBytes)
        self.versionLimit = max(0, versionLimit)
        self.watcherLatency = max(.zero, watcherLatency)
        self.discard = discard
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe fileExecutor.asUnownedSerialExecutor() }
    private var unusedFile: URL { directory.appending(component: UUID().uuidString).appendingPathExtension(for: .json) }

    // --- [READING]

    @discardableResult public func read() throws(InterfaceError) -> Catalog { try read(at: directory) }

    private func read(at directory: URL) throws(InterfaceError) -> Catalog {
        let (catalog, updates) = try Catalog.load(reading: directory, maximumDocumentBytes: maximumDocumentBytes, reusing: published)
        published = catalog
        broadcast.enqueue(updates)?()
        return catalog
    }

    public func versions(of entry: Entry) -> [(date: Date?, document: ThemeDocument)] {
        Self.versions(of: entry.file).compactMap { version in
            (try? ThemeDocument(contentsOf: version.url, maximumBytes: maximumDocumentBytes)).map { document in (date: version.modificationDate, document: document) }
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
        return try writing(file) { directory, target throws(InterfaceError) in
            let catalog = try read(at: directory)
            switch (entry, catalog.entries[id]) {
            case (let entry?, _) where entry.document.id != id: throw .mismatchedReplacement(original: entry.document.id, replacement: id)
            case (let entry?, let current) where entry.file != target || entry != current: throw .staleDocument(id)
            case (let entry?, _) where contents == entry.contents || contents == nil && entry.document == document: return entry
            case (nil, _) where catalog.resolutions[id] != nil: throw .duplicateDocument(id)
            case (nil, _) where catalog.contents.keys.contains(target): throw .staleFile(target)
            case (_, _): return try write(document, to: target, in: catalog, at: directory, contents: contents)
            }
        }
    }

    @discardableResult public func add(_ document: ThemeDocument) throws(InterfaceError) -> Entry {
        try writing(unusedFile) { directory, target throws(InterfaceError) in
            let catalog = try read(at: directory)
            return try write(catalog.resolutions[document.id] == nil ? document : catalog.copy(of: document), to: target, in: catalog, at: directory)
        }
    }

    @discardableResult public func add(contentsOf files: [URL]) throws(InterfaceError) -> [Entry] {
        try files.mapCollectingErrors { file throws(InterfaceError) in
            let document = try [file].withSecurityScope { () throws(InterfaceError) in try ThemeDocument(contentsOf: file, maximumBytes: maximumDocumentBytes) }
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
        try writing(file, options: .forDeleting) { directory, target throws(InterfaceError) -> Void in
            let catalog = try read(at: directory)
            switch catalog.contents[target] {
            case let revision? where matching(catalog, revision):
                try InterfaceError.catching(discard(target)) { failure in .file(target, failure) }
                _ = try read(at: directory)
            case .some, nil: throw stale
            }
        }
    }

    private func write(_ document: ThemeDocument, to file: URL, in catalog: Catalog, at directory: URL, contents: Data? = nil) throws(InterfaceError) -> Entry {
        _ = try document.resolve { id in catalog.entries[id]?.document }
        let data =
            switch contents {
            case let bytes?: try document.bounded(bytes, maximumBytes: maximumDocumentBytes)
            case nil: try document.encoded(maximumBytes: maximumDocumentBytes)
            }
        let isStored = catalog.contents.keys.contains(file)
        try InterfaceError.filing(file) { try isStored ? replace(file, with: data) : data.write(to: file, options: .withoutOverwriting) }
        return switch try read(at: directory).entries[document.id] {
        case let saved? where saved.file == file && saved.contents == data: saved
        case .some, nil: throw .staleDocument(document.id)
        }
    }

    private func replace(_ file: URL, with data: Data) throws(any Error) {
        let staging = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { attempt("Left a staging folder of a theme behind") { try FileManager.default.removeItem(at: staging) } }
        let staged = staging.appending(component: file.lastPathComponent)
        try data.write(to: staged)
        attempt("Kept no earlier version of a theme") { _ = try NSFileVersion.addOfItem(at: file, withContentsOf: file) }
        attempt("Left older versions of a theme in place") { try Self.versions(of: file).dropFirst(versionLimit).forEach { version in try version.remove() } }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: staged)
    }

    private func attempt(_ consequence: Logger.Message, _ work: () throws(any Error) -> Void) {
        do { try work() } catch { Self.logger.warning(consequence, metadata: ["error": "\(error.localizedDescription)"]) }
    }

    private func writing<Value>(_ file: URL, options: NSFileCoordinator.WritingOptions = [], _ body: (_ directory: URL, _ target: URL) throws(InterfaceError) -> Value) throws(InterfaceError) -> Value
    {
        try InterfaceError.filing(directory) { try directory.createDirectory() }
        var refusal: NSError?
        var outcome: Result<Value, InterfaceError>?
        unsafe NSFileCoordinator().coordinate(writingItemAt: directory, options: [], writingItemAt: file, options: options, error: &refusal) { directory, target in
            let located = directory.appending(component: target.lastPathComponent)
            outcome = Result { () throws(InterfaceError) in
                try InterfaceError.require(target.standardizedFileURL == located.standardizedFileURL, .staleFile(target))
                return try body(directory, located)
            }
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
                    try InterfaceError.checkCancellation()
                    _ = try await store?.read()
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
