internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreFoundation
public import CoreServices.LaunchServices
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
internal import System
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    @MemberwiseInit(.internal) public struct Listing: Encodable, Equatable, Sendable {
        public struct Unreadable: Encodable, Equatable, Error {
            public let url: URL?
            public let failure: ApplicationError
        }

        private enum CodingKeys: CodingKey {
            case installations
            case unreadable
        }

        public let installations: [Installation]
        public let unreadable: [Unreadable]
        @Init(default: [:]) public let refreshes: [URL: UInt64]

        public func filter(_ isIncluded: (Installation) -> Bool) -> Self {
            let selected = installations.filter(isIncluded)
            let kept = selected.lazy.compactMap { copy in refreshes[copy.url].map { (copy.url, $0) } }
            return Self(installations: selected, unreadable: unreadable, refreshes: Dictionary(uniqueKeysWithValues: kept))
        }
    }

    public enum Handler: Hashable, Sendable {
        case contentType(UTType)
        case url(URL)
        case urlScheme(String)
        case contentTypeOfFile(URL)

        fileprivate static func schemeURL(_ scheme: String) throws(ApplicationError) -> URL {
            let components = try ApplicationError.require(URLComponents(string: scheme + ":", encodingInvalidCharacters: false), or: .invalidData)
            try ApplicationError.require(components.scheme == scheme, .invalidData)
            return try ApplicationError.require(components.url, or: .invalidData)
        }
    }

    public struct Openers: Equatable, Sendable {
        public let defaultURL: URL?
        public let listing: Listing
    }

    public enum SearchScope: Equatable, Sendable {
        case computer
        case directories([URL])

        fileprivate var roots: [URL] {
            switch self {
            case .computer: FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask)
            case .directories(let directories): directories
            }
        }
    }

    public struct SearchConfiguration: Equatable, Sendable {
        public var includesRunningApplications: Bool
        public var bufferCapacity: Int { didSet { bufferCapacity = max(1, bufferCapacity) } }
        public var fileEventLatency: Duration { didSet { fileEventLatency = max(.zero, fileEventLatency) } }
        public var notificationBatchingInterval: Duration?
        public var includesRepeatedListings: Bool

        public init(
            includesRunningApplications: Bool = true, bufferCapacity: Int = 1, fileEventLatency: Duration = .zero, notificationBatchingInterval: Duration? = nil, includesRepeatedListings: Bool = false
        ) {
            (self.includesRunningApplications, self.includesRepeatedListings) = (includesRunningApplications, includesRepeatedListings)
            (self.bufferCapacity, self.fileEventLatency) = (max(1, bufferCapacity), max(.zero, fileEventLatency))
            self.notificationBatchingInterval = notificationBatchingInterval
        }
    }
}

extension NSMetadataItem { fileprivate var applicationPath: FilePath? { (value(forAttribute: NSMetadataItemPathKey) as? String).map { FilePath($0) } } }

private struct DidUpdateMessage<Subject>: NotificationCenter.MainActorMessage {
    static var name: Notification.Name { .NSMetadataQueryDidUpdate }
    let paths: Set<FilePath>?

    static func makeMessage(_ notification: Notification) -> Self? {
        let keys = [NSMetadataQueryUpdateAddedItemsKey, NSMetadataQueryUpdateChangedItemsKey, NSMetadataQueryUpdateRemovedItemsKey]
        let groups = keys.compactMap { key in notification.userInfo?[key] } as? [[NSMetadataItem]]
        let items = (groups ?? []).joined()
        let paths = items.compactMap(\.applicationPath)
        return Self(paths: !items.isEmpty && paths.count == items.count ? Set(paths) : nil)
    }
}

@MainActor final class ApplicationQuery {
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let gathered = Deferred<Void, Installation.Listing.Unreadable>()
    private let directories: [URL]
    private let name: String?
    private let indexed: @MainActor () -> [URL]
    private let running: @MainActor () -> [URL]
    private let configuration: Installation.SearchConfiguration?
    private var query: NSMetadataQuery?
    private var indexedURLs: [URL]?
    private var observations: [NotificationCenter.ObservationToken] = []
    private var fileFailure: Installation.Listing.Unreadable?
    private var updates: Set<FilePath>? = []
    private var pending: [FilePath: FileEvent.Flags]? = [:]
    private var mappings: [URL: URL] = [:]
    private var previous: [URL: Installation] = [:]
    private var refreshes: [URL: UInt64] = [:]
    private var revision: UInt64 = 0

    init(named name: String? = nil, directories: [URL], configuration: Installation.SearchConfiguration? = nil, indexed: @escaping @MainActor () -> [URL], running: @escaping @MainActor () -> [URL]) {
        (self.name, self.directories, self.indexed, self.running) = (name, Array(directories.uniqued()), indexed, running)
        self.configuration = configuration
    }

    convenience init(named name: String?, in scope: Installation.SearchScope, configuration: Installation.SearchConfiguration) {
        let directories = scope.roots
        let query = NSMetadataQuery()
        let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeTreeKey, UTType.applicationBundle.identifier)
        let named = name.map { name in NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name) }
        query.predicate = named.map { named in NSCompoundPredicate(andPredicateWithSubpredicates: [applications, named]) } ?? applications
        query.searchScopes = scope == .computer ? [] : directories
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
        query.operationQueue = .main
        query.notificationBatchingInterval = configuration.notificationBatchingInterval.map { max(.zero, $0) / .seconds(1) } ?? query.notificationBatchingInterval
        self.init(
            named: name, directories: directories, configuration: configuration,
            indexed: { (0..<query.resultCount).compactMap { (query.result(at: $0) as? NSMetadataItem)?.applicationPath?.url(isDirectory: true) } },
            running: {
                (configuration.includesRunningApplications ? RunningApplication.listed : []).compactMap { app in
                    !app.isTerminated && app.activationPolicy == .regular && app.bundleIdentifier != nil ? app.bundleURL : nil
                }
            })
        observations = [
            NotificationCenter.default.addObserver(of: query, for: .didFinishGathering) { [weak self] _ in await self?.gather() },
            NotificationCenter.default.addObserver(of: query, for: DidUpdateMessage<NSMetadataQuery>.self) { [weak self] message in self?.update(message.paths) }
        ]
        switch scope {
        case .directories([]): gather()
        case _ where query.start(): self.query = query
        case .directories, .computer: gather(started: false)
        }
    }

    isolated deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
        query?.stop()
    }

    private func readIndex() -> [URL] {
        query?.disableUpdates()
        defer { query?.enableUpdates() }
        let urls = indexed()
        indexedURLs = urls.count == query?.resultCount ? urls : nil
        return urls
    }

    func gather(started: Bool = true) {
        indexedURLs = nil
        gathered.resolve(with: started ? .success(()) : .failure(.init(url: nil, failure: .refused)))
        changes.continuation.yield()
    }

    func update(_ paths: Set<FilePath>?) {
        indexedURLs = nil
        updates = paths.flatMap { updates?.union($0) }
        changes.continuation.yield()
    }

    func receive(_ change: Result<FileEvent.Batch, FileError>) {
        switch change {
        case .success(let batch): merge(batch.events.lazy.map { ($0.path, $0.flags) }, needsRescan: batch.needsRescan)
        case .failure(let error):
            fileFailure = .init(url: nil, failure: .file(error))
            receive([:], needsRescan: true)
        }
    }

    func receive(_ events: [FilePath: FileEvent.Flags], needsRescan: Bool = false) { merge(events.lazy.map { ($0.key, $0.value) }, needsRescan: needsRescan) }

    private func merge<Events: Sequence>(_ events: Events, needsRescan: Bool) where Events.Element == (FilePath, FileEvent.Flags) {
        pending = needsRescan ? nil : pending
        pending?.merge(events) { prior, flags in prior.union(flags) }
        changes.continuation.yield()
    }

    private func scan(_ roots: [URL]) async -> [[Result<URL, Installation.Listing.Unreadable>]] { await roots.concurrentMap { root in await Installation.applicationsOnDisk(in: [root]) } }

    func listing() async throws(ApplicationError) -> Installation.Listing {
        async let entries = scan(directories)
        _ = await gathered.outcome()
        try ApplicationError.checkCancellation()
        return try await compose(disk: entries.flatMap(\.self), changes: nil, watching: [])
    }

    func search(
        bufferCapacity: Int = 1, fileEventLatency: Duration? = nil, observingRunning: Bool = false, includesRepeatedListings: Bool = false
    ) -> some AsyncSequence<Installation.Listing, Never> & Sendable {
        let capacity = configuration?.bufferCapacity ?? max(1, bufferCapacity)
        let repeats = configuration?.includesRepeatedListings ?? includesRepeatedListings
        let listings = ThrowingStream<Installation.Listing, Never>(bufferingPolicy: .bufferingNewest(capacity)) { [self] output in
            let latency = configuration?.fileEventLatency ?? fileEventLatency
            let files = directories.isEmpty ? nil : latency.map { FileEvent.events(of: directories, latency: $0) }
            let launches = (configuration?.includesRunningApplications ?? observingRunning) ? RunningApplication.listingChanges() : nil
            let watched = files == nil ? [] : directories.compactMap(FilePath.init)
            defer { files?.cancel() }
            async let _: Void? = files?.results().forEach { result in await self.receive(result) }
            async let _: Void? = launches?.map { _ in await Set(self.running()) }.removeDuplicates().adjacentPairs().forEach { earlier, later in
                await self.update(Set(earlier.symmetricDifference(later).compactMap(FilePath.init)))
            }
            var signals = changes.stream.makeAsyncIterator()
            var disk: [URL: [Result<URL, Installation.Listing.Unreadable>]] = [:]
            do throws(ApplicationError) {
                while await signals.next(isolation: #isolation) != nil {
                    try ApplicationError.checkCancellation()
                    let events = exchange(&pending, with: [:])
                    let updated = exchange(&updates, with: [])
                    let paths = events.flatMap { updated?.union($0.keys) }
                    indexedURLs = events == nil ? nil : indexedURLs
                    let active = fileFailure == nil ? watched : []
                    let roots = active.isEmpty ? directories : events.map { affectedRoots(in: disk, by: $0) } ?? directories
                    let gathering = gathered.result
                    let scans = roots.isEmpty ? [] : await scan(roots)
                    disk.merge(zip(roots, scans)) { _, latest in latest }
                    switch gathering {
                    case nil: continue
                    case .some where disk.count < directories.count: continue
                    case .some:
                        let entries = directories.flatMap { disk[$0] ?? [] }
                        output.yield(try await compose(disk: entries, changes: paths, watching: active))
                    }
                }
            } catch .cancelled { return } catch { output.yield(.init(installations: [], unreadable: [.init(url: nil, failure: error)])) }
        }
        return listings.prefix { _ in !Task.isCancelled }.removeDuplicates { earlier, later in !repeats && earlier == later }.singleReader()
    }

    private func affectedRoots(in disk: [URL: [Result<URL, Installation.Listing.Unreadable>]], by events: [FilePath: FileEvent.Flags]) -> [URL] {
        let moves = events.compactMap { path, flags in flags.changesApplications ? path : nil }
        return moves.isEmpty
            ? []
            : directories.filter { directory in
                let packages = Set((disk[directory] ?? []).compactMap { $0.success.flatMap(FilePath.init) })
                return FilePath(directory).map { root in moves.contains { path in path.starts(with: root) && !path.ancestors.dropFirst().contains(where: packages.contains) } } ?? true
            }
    }

    private func compose(disk: [Result<URL, Installation.Listing.Unreadable>], changes: Set<FilePath>?, watching roots: [FilePath]) async throws(ApplicationError) -> Installation.Listing {
        let applications = running()
        let candidates = (indexedURLs ?? readIndex()) + disk.compactMap(\.success) + applications
        let retained = changes == nil ? [:] : previous
        let unreadable = [gathered.result?.failure, fileFailure].compactMap(\.self) + disk.compactMap(\.failure)
        let found = try await Installation.read(candidates, reusing: retained, resolving: mappings, after: changes ?? [], watching: roots)
        mappings = found.mappings
        revision += 1
        previous = found.listing.installations.keyed(by: \.url)
        refreshes = revision == 1 ? [:] : previous.compactMapValues { copy in found.reused.contains(copy.url) ? refreshes[copy.url] : revision }
        let listing = Installation.Listing(installations: found.listing.installations, unreadable: unreadable + found.listing.unreadable, refreshes: refreshes)
        return name.map { name in listing.filter { installation in installation.isNamed(name) } } ?? listing
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @concurrent static func read(
        _ candidates: [URL], reusing previous: [URL: Self] = [:], resolving earlier: [URL: URL] = [:], after changes: Set<FilePath> = [], watching roots: [FilePath] = []
    ) async throws(ApplicationError) -> (listing: Listing, mappings: [URL: URL], reused: Set<URL>) {
        func readings<Value: Sendable>(_ urls: [URL], reusing cached: (URL) -> Value?, _ load: @escaping @Sendable (URL) throws(ApplicationError) -> Value) async -> [Result<Value, Listing.Unreadable>]
        {
            await urls.concurrentMap(
                reusing: { cached($0).map(Result.success) },
                { url in do throws(ApplicationError) { return .success(try await blocking { () throws(ApplicationError) in try load(url) }) } catch { return .failure(.init(url: url, failure: error)) }
                })
        }
        let unique = Array(candidates.uniqued())
        @Sendable func watched(_ url: URL) -> Bool {
            FilePath(url).map { path in roots.contains { root in path.starts(with: root) } && (changes.isEmpty || !path.ancestors.contains(where: changes.contains)) } == true
        }
        let resolved = await readings(unique, reusing: { candidate in previous[candidate] != nil && earlier[candidate] == candidate && watched(candidate) ? candidate : nil }, resolvedBundle)
        try ApplicationError.checkCancellation()
        let mappings: [URL: URL] = Dictionary(uniqueKeysWithValues: zip(unique, resolved).compactMap { original, result in result.success.map { (original, $0) } })
        let bundles = Array(resolved.compactMap(\.success).uniqued())
        let redirects =
            previous.isEmpty
            ? []
            : chain(earlier.keys, mappings.keys).uniqued().flatMap { original -> [FilePath] in
                let (old, new) = (earlier[original], mappings[original])
                let changed = old != new || original != new && FilePath(original).map { path in changes.contains { path.starts(with: $0) || $0.starts(with: path) } } == true
                return changed ? [old, new].compactMap { $0.flatMap(FilePath.init) } : []
            }
        let affected = changes.union(redirects)
        let retained = previous.filter { _, copy in copy.canReuse(after: affected) }
        @Sendable func load(_ bundle: URL) throws(ApplicationError) -> (copy: Self?, reused: Bool) {
            switch retained[bundle] {
            case let copy? where copy.isCurrent: return (copy, true)
            default:
                do throws(ApplicationError) { return (try Self(resolvedDirectory: bundle), false) } catch .absent {
                    try ApplicationError.require(ApplicationError.catching(bundle.status(), as: ApplicationError.file) == nil, .absent)
                    return (nil, false)
                }
            }
        }
        let reads = await readings(bundles, reusing: { url in watched(url) ? retained[url].map { (copy: Optional($0), reused: true) } : nil }, load)
        try ApplicationError.checkCancellation()
        let available = reads.compactMap(\.success)
        let listing = Listing(installations: available.compactMap(\.copy), unreadable: resolved.compactMap(\.failure) + reads.compactMap(\.failure))
        return (listing, mappings, Set(available.lazy.filter(\.reused).compactMap(\.copy?.url)))
    }

    // --- [SEARCH]

    @MainActor public static func listing(named name: String? = nil, in scope: SearchScope = .computer, includingRunningApplications: Bool = true) async throws(ApplicationError) -> Listing {
        try await ApplicationQuery(named: name, in: scope, configuration: .init(includesRunningApplications: includingRunningApplications)).listing()
    }

    @MainActor public static func search(named name: String? = nil, in scope: SearchScope = .computer, configuration: SearchConfiguration = .init()) -> some AsyncSequence<Listing, Never> & Sendable {
        ApplicationQuery(named: name, in: scope, configuration: configuration).search()
    }

    @concurrent static func applicationsOnDisk(
        in roots: [URL],
        enumerating entries: @escaping @Sendable (URL, @escaping (URL, any Error) -> Bool) -> FileManager.DirectoryEnumerator? = { root, failed in
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentTypeKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: failed)
        }
    ) async -> [Result<URL, Listing.Unreadable>] {
        await withTaskExecutorPreference(blockingCalls) {
            roots.flatMap { root in
                var refused: [Result<URL, Listing.Unreadable>] = []
                let enumerator = entries(root) { url, error in
                    refused.append(.failure(Listing.Unreadable(url: url, failure: ApplicationError(error))))
                    return true
                }
                let urls = enumerator?.lazy.prefix { _ in !Task.isCancelled }.compactMap { entry in entry as? URL }
                let found: [Result<URL, Listing.Unreadable>]? = urls?.compactMap { url in
                    do { return try url.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationBundle) == true ? .success(url) : nil } catch {
                        return .failure(.init(url: url, failure: ApplicationError(error)))
                    }
                }
                return (found ?? [.failure(.init(url: root, failure: .refused))]) + refused
            }
        }
    }

    // --- [HANDLERS]

    static func registeredURLs(for identifier: String, including running: [URL]) -> [URL] { Array((NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier) + running).uniqued()) }

    public static func copies(ofBundleIdentifier identifier: String, including running: [URL] = [], in directories: [URL] = []) async throws(ApplicationError) -> Listing {
        let disk = await applicationsOnDisk(in: directories)
        let copies = try await blocking { () throws(ApplicationError) in
            let candidates = disk.compactMap(\.success).filter { url in
                let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any]
                return info?[kCFBundleIdentifierKey as String] as? String == identifier
            }
            return registeredURLs(for: identifier, including: running + candidates)
        }
        let found = try await read(copies).listing
        return Listing(installations: found.installations.filter { $0.identifier == identifier }, unreadable: found.unreadable + disk.compactMap(\.failure))
    }

    public static func opening(_ target: Handler) async throws(ApplicationError) -> Openers {
        let (preferred, suitable): (URL?, [URL]) = try await blocking { () throws(ApplicationError) in
            let workspace = NSWorkspace.shared
            func applications(for type: UTType) -> (URL?, [URL]) { (workspace.urlForApplication(toOpen: type), workspace.urlsForApplications(toOpen: type)) }
            func applications(opening url: URL) -> (URL?, [URL]) { (workspace.urlForApplication(toOpen: url), workspace.urlsForApplications(toOpen: url)) }
            switch target {
            case .contentType(let type): return applications(for: type)
            case .contentTypeOfFile(let file):
                let type = try ApplicationError.catching { try file.currentResourceValues(forKeys: [.contentTypeKey]).contentType }
                return try applications(for: ApplicationError.require(type, or: .absent))
            case .urlScheme(let scheme): return try applications(opening: Handler.schemeURL(scheme))
            case .url(let document):
                try requireReachable([document])
                return applications(opening: document)
            }
        }
        return try await openers(preferring: preferred, among: suitable)
    }

    static func openers(preferring preferred: URL?, among suitable: [URL]) async throws(ApplicationError) -> Openers {
        let found = try await read([preferred].compactMap(\.self) + suitable)
        return Openers(defaultURL: preferred.map { url in found.mappings[url] ?? url }, listing: found.listing)
    }

    public func canAccept(_ item: URL, role: LSRolesMask = .all, flags: LSAcceptanceFlags = .acceptDefault) async throws(ApplicationError) -> Bool {
        try await blocking { () throws(ApplicationError) in
            var accepts = DarwinBoolean(false)
            let status = unsafe LSCanURLAcceptURL(item as CFURL, url as CFURL, role, flags, &accepts)
            try Self.requireSuccess(status)
            return accepts.boolValue
        }
    }

    public func register(forceUpdate: Bool = false) async throws(ApplicationError) {
        try await blocking { () throws(ApplicationError) in
            try requireSelection()
            try Self.requireSuccess(LSRegisterURL(url as CFURL, forceUpdate))
        }
    }

    private static func requireSuccess(_ status: OSStatus) throws(ApplicationError) {
        try ApplicationError.require(status == noErr, .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
    }

    public func makeDefault(for target: Handler, within limit: Duration? = nil) async throws(ApplicationError) {
        let deadline = limit.map { ContinuousClock.now.advanced(by: $0) }
        try await blocking(by: deadline) { () throws(ApplicationError) in try requireSelection() }
        try await Self.submitted(until: deadline, expiring: .deadlineExpired) { (answer: Deferred<Void, ApplicationError>) throws(ApplicationError) in
            let workspace = NSWorkspace.shared
            @Sendable func finish(_ error: (any Error)?) { answer.resolve(with: error.map { .failure(ApplicationError($0)) } ?? .success(())) }
            switch target {
            case .contentType(let type): workspace.setDefaultApplication(at: url, toOpen: type, completion: finish)
            case .url(let file) where file.isFileURL: workspace.setDefaultApplication(at: url, toOpenFileAt: file, completion: finish)
            case .url(let target): workspace.setDefaultApplication(at: url, toOpenURLsWithScheme: try ApplicationError.require(target.scheme, or: .invalidData), completion: finish)
            case .urlScheme(let scheme):
                _ = try Handler.schemeURL(scheme)
                workspace.setDefaultApplication(at: url, toOpenURLsWithScheme: scheme, completion: finish)
            case .contentTypeOfFile(let file): workspace.setDefaultApplication(at: url, toOpenContentTypeOfFileAt: file, completion: finish)
            }
        }
    }
}

extension FileEvent.Flags {
    fileprivate var changesApplications: Bool {
        !isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed, .itemCloned, .itemFinderInfoMod])
            || contains(.itemIsSymlink) && !isDisjoint(with: [.itemModified, .itemXattrMod, .itemInodeMetaMod])
    }
}
