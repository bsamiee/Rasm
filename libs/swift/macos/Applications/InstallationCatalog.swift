internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
internal import System
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    public struct Listing: Encodable, Equatable, Sendable {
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

        package let refreshes: [URL: UInt64]

        init(installations: [Installation], unreadable: [Unreadable], refreshes: [URL: UInt64] = [:]) { (self.installations, self.unreadable, self.refreshes) = (installations, unreadable, refreshes) }

        public func filter(_ isIncluded: (Installation) -> Bool) -> Self {
            let selected = installations.filter(isIncluded)
            let kept = selected.compactMap { copy in refreshes[copy.url].map { revision in (copy.url, revision) } }
            return Self(installations: selected, unreadable: unreadable, refreshes: Dictionary(uniqueKeysWithValues: kept))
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

        public init(includesRunningApplications: Bool = true, bufferCapacity: Int = 1, fileEventLatency: Duration = .zero) {
            self.includesRunningApplications = includesRunningApplications
            self.bufferCapacity = max(1, bufferCapacity)
            self.fileEventLatency = max(.zero, fileEventLatency)
        }
    }
}

private struct DidUpdateMessage<Subject>: NotificationCenter.MainActorMessage {
    static var name: Notification.Name { .NSMetadataQueryDidUpdate }
    let paths: Set<FilePath>?

    static func makeMessage(_ notification: Notification) -> Self? {
        let keys = [NSMetadataQueryUpdateAddedItemsKey, NSMetadataQueryUpdateChangedItemsKey, NSMetadataQueryUpdateRemovedItemsKey]
        let groups = keys.compactMap { key in notification.userInfo?[key] } as? [[NSMetadataItem]]
        let items = (groups ?? []).joined()
        let paths = items.compactMap { item in (item.value(forAttribute: NSMetadataItemPathKey) as? String).map { path in FilePath(path) } }
        return Self(paths: !items.isEmpty && paths.count == items.count ? Set(paths) : nil)
    }
}

@MainActor final class ApplicationQuery {
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let gathered = Deferred<Void, Never>()
    private let directories: [URL]
    private let name: String?
    private let indexed: @MainActor () -> [URL]
    private let running: @MainActor () -> [URL]
    private var runningMembership: Set<URL>?
    private var query: NSMetadataQuery?
    private var observations: [NotificationCenter.ObservationToken] = []
    private var indexFailure: Installation.Listing.Unreadable?
    private var fileFailure: Installation.Listing.Unreadable?
    private var updates: Set<FilePath>? = []
    private var pending: [FilePath: FileEvent.Flags] = [:]
    private var needsRescan = false
    private var mappings: [URL: URL] = [:]
    private var previous: [URL: Installation] = [:]
    private var refreshes: [URL: UInt64] = [:]
    private var revision: UInt64 = 0

    init(named name: String? = nil, directories: [URL], indexed: @escaping @MainActor () -> [URL], running: @escaping @MainActor () -> [URL]) {
        (self.name, self.directories, self.indexed, self.running) = (name, Array(directories.uniqued()), indexed, running)
    }

    convenience init(named name: String?, in scope: Installation.SearchScope, includingRunningApplications includesRunning: Bool) {
        let directories = scope.roots
        let query = NSMetadataQuery()
        let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
        let named = name.map { name in NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name) }
        query.predicate = named.map { named in NSCompoundPredicate(andPredicateWithSubpredicates: [applications, named]) } ?? applications
        query.searchScopes = scope == .computer ? [] : directories
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
        query.valueListAttributes = [NSMetadataItemPathKey]
        query.operationQueue = .main
        self.init(
            named: name, directories: directories,
            indexed: {
                query.disableUpdates()
                defer { query.enableUpdates() }
                return (0..<query.resultCount).compactMap { index in
                    (query.value(ofAttribute: NSMetadataItemPathKey, forResultAt: index) as? String).map { path in URL(filePath: path, directoryHint: .isDirectory) }
                }
            },
            running: {
                (includesRunning ? RunningApplication.listed : []).compactMap { app in
                    !app.isTerminated && app.activationPolicy == .regular && app.bundleIdentifier != nil ? app.bundleURL : nil
                }
            })
        observations = [
            NotificationCenter.default.addObserver(of: query, for: .didFinishGathering) { [weak self] _ in await self?.gather() },
            NotificationCenter.default.addObserver(of: query, for: DidUpdateMessage<NSMetadataQuery>.self) { [weak self] message in self?.update(message.paths) }
        ]
        let started = scope != .directories([]) && query.start()
        switch scope {
        case _ where started: self.query = query
        case .directories([]): gather()
        default: gather(started: false)
        }
    }

    isolated deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
        query?.stop()
    }

    func gather(started: Bool = true) {
        indexFailure = started ? nil : .init(url: nil, failure: .refused)
        gathered.resolve()
        changes.continuation.yield()
    }

    func update(_ paths: Set<FilePath>?) {
        updates = paths.flatMap { updates?.union($0) }
        changes.continuation.yield()
    }

    func runningChanged() {
        let current = Set(running())
        let changed = exchange(&runningMembership, with: current)?.symmetricDifference(current) ?? []
        switch changed.first {
        case .some: update(Set(changed.compactMap(FilePath.init)))
        case nil: ()
        }
    }

    func receive(_ change: Result<FileEvent.Batch, FileError>) {
        switch change {
        case .success(let batch):
            receive(Dictionary(batch.events.lazy.map { ($0.path, $0.flags) }, uniquingKeysWith: { earlier, later in earlier.union(later) }), needsRescan: batch.needsRescan)
        case .failure(let error):
            fileFailure = .init(url: nil, failure: .file(error))
            receive([:], needsRescan: true)
        }
    }

    func receive(_ events: [FilePath: FileEvent.Flags], needsRescan: Bool = false) {
        events.forEach { path, flags in pending[path, default: []].formUnion(flags) }
        self.needsRescan = self.needsRescan || needsRescan
        changes.continuation.yield()
    }

    func listing() async throws(ApplicationError) -> Installation.Listing {
        async let entries = Installation.applicationsOnDisk(in: directories)
        _ = await gathered.outcome()
        try ApplicationError.checkCancellation()
        return try await compose(disk: entries, changes: nil)
    }

    func search(bufferCapacity: Int = 1, fileEventLatency: Duration? = nil, observingRunning: Bool = false) -> some AsyncSequence<Installation.Listing, Never> & Sendable {
        let (listings, continuation) = AsyncStream<Installation.Listing>.makeStream(bufferingPolicy: .bufferingNewest(max(1, bufferCapacity)))
        let following = Task { @MainActor in
            let files = directories.isEmpty ? nil : fileEventLatency.map { FileEvent.events(of: directories, latency: $0) }
            let launches = observingRunning ? RunningApplication.listingChanges() : nil
            defer {
                files?.cancel()
                continuation.finish()
            }
            async let _: Void? = files?.results().forEach { result in await self.receive(result) }
            async let _: Void? = launches?.forEach { _ in await self.runningChanged() }
            var disk: [URL: [Result<URL, Installation.Listing.Unreadable>]] = [:]
            await changes.stream.forEach { _ in
                let events = exchange(&pending, with: [:])
                let lost = exchange(&needsRescan, with: false) || fileFailure != nil
                updates = lost ? nil : updates?.union(events.keys)
                let ready = files == nil || lost || !disk.isEmpty || !events.isEmpty
                let roots = lost || (disk.isEmpty && ready) ? directories : affectedRoots(in: disk, by: events)
                let pass = ready ? gathered.result : nil
                let paths = pass == nil ? nil : exchange(&updates, with: [])
                let scans = await roots.concurrentMap { root in await Installation.applicationsOnDisk(in: [root]) }
                disk.merge(zip(roots, scans), uniquingKeysWith: { _, latest in latest })
                switch pass {
                case .success? where !Task.isCancelled:
                    let entries = directories.flatMap { disk[$0] ?? [] }
                    do throws(ApplicationError) { continuation.yield(try await compose(disk: entries, changes: paths)) } catch { continuation.finish() }
                default: ()
                }
            }
        }
        continuation.onTermination = { _ in following.cancel() }
        return listings.removeDuplicates { earlier, later in !Task.isCancelled && earlier == later }.prefix { _ in !Task.isCancelled }
    }

    private func affectedRoots(in disk: [URL: [Result<URL, Installation.Listing.Unreadable>]], by events: [FilePath: FileEvent.Flags]) -> [URL] {
        let moves = events.compactMap { path, flags in flags.changesApplications ? path : nil }
        return moves.isEmpty ? [] : directories.filter { directory in
            let packages = Set((disk[directory] ?? []).compactMap { $0.success.flatMap(FilePath.init) })
            return FilePath(directory).map { root in
                moves.contains { path in path.starts(with: root) && !path.ancestors.dropFirst().contains(where: packages.contains) }
            } ?? true
        }
    }

    private func compose(disk: [Result<URL, Installation.Listing.Unreadable>], changes: Set<FilePath>?) async throws(ApplicationError) -> Installation.Listing {
        let (index, applications) = (indexed(), running())
        runningMembership = Set(applications)
        let candidates = index + disk.compactMap(\.success) + applications
        let retained = changes == nil ? [:] : previous
        let roots = fileFailure == nil && changes != nil ? directories.compactMap(FilePath.init) : []
        let found = try await Installation.read(candidates, reusing: retained, resolving: mappings, after: changes ?? [], watching: roots)
        mappings = found.mappings
        revision += 1
        refreshes =
            revision == 1
            ? [:]
            : Dictionary(
                uniqueKeysWithValues: found.listing.installations.compactMap { copy -> (URL, UInt64)? in
                    let url = copy.url
                    return found.reused.contains(url) ? refreshes[url].map { (url, $0) } : (url, revision)
                })
        previous = Dictionary(uniqueKeysWithValues: found.listing.installations.map { ($0.url, $0) })
        let unreadable = [indexFailure, fileFailure].compactMap(\.self) + disk.compactMap(\.failure) + found.listing.unreadable
        let listing = Installation.Listing(installations: found.listing.installations, unreadable: unreadable, refreshes: refreshes)
        return name.map { name in listing.filter { installation in installation.isNamed(name) } } ?? listing
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @concurrent fileprivate static func read(
        _ candidates: [URL], reusing previous: [URL: Self] = [:], resolving earlier: [URL: URL] = [:], after changes: Set<FilePath> = [], watching roots: [FilePath] = []
    ) async throws(ApplicationError) -> (listing: Listing, mappings: [URL: URL], reused: Set<URL>) {
        func readings<Value: Sendable>(_ urls: [URL], reusing cached: (URL) -> Value?, _ load: @escaping @Sendable (URL) throws(ApplicationError) -> Value) async -> [Result<Value, Listing.Unreadable>]
        {
            await urls.concurrentMap(
                reusing: { url in cached(url).map(Result.success) },
                { url in
                    await Result { () async throws(ApplicationError) in try await blocking { () throws(ApplicationError) in try load(url) } }.mapError { failure in
                        Listing.Unreadable(url: url, failure: failure)
                    }
                })
        }
        let unique = Array(candidates.uniqued())
        @Sendable func watched(_ url: URL) -> Bool {
            FilePath(url).map { path in roots.contains { root in path.starts(with: root) } && !changes.contains { change in path.starts(with: change) } } == true
        }
        let resolved = await readings(unique, reusing: { candidate in watched(candidate) ? earlier[candidate] : nil }, resolvedBundle)
        try ApplicationError.checkCancellation()
        let pairs = zip(unique, resolved)
        let mappings: [URL: URL] = Dictionary(uniqueKeysWithValues: pairs.compactMap { original, result in result.success.map { (original, $0) } })
        let bundles = Array(resolved.compactMap(\.success).uniqued())
        let redirects =
            previous.isEmpty
            ? []
            : Set(earlier.keys).union(mappings.keys).flatMap { original -> [FilePath] in
                let changed = earlier[original] != mappings[original] || FilePath(original).map { path in changes.contains { change in path.starts(with: change) } } == true
                return changed ? [earlier[original], mappings[original]].compactMap { $0.flatMap(FilePath.init) } : []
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
        try await ApplicationQuery(named: name, in: scope, includingRunningApplications: includingRunningApplications).listing()
    }

    @MainActor public static func search(named name: String? = nil, in scope: SearchScope = .computer, configuration: SearchConfiguration = .init()) -> some AsyncSequence<Listing, Never> & Sendable {
        ApplicationQuery(named: name, in: scope, includingRunningApplications: configuration.includesRunningApplications)
            .search(bufferCapacity: configuration.bufferCapacity, fileEventLatency: configuration.fileEventLatency, observingRunning: configuration.includesRunningApplications)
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
                let bundles = enumerator?.lazy.prefix { _ in !Task.isCancelled }.compactMap { entry in entry as? URL }.filter { entry in
                    do { return try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationBundle) == true } catch {
                        refused.append(.failure(Listing.Unreadable(url: entry, failure: ApplicationError(error))))
                        return false
                    }
                }
                let found: [Result<URL, Listing.Unreadable>] = bundles.map { bundles in bundles.map(Result.success) } ?? [.failure(Listing.Unreadable(url: root, failure: .refused))]
                return found + refused
            }
        }
    }

    // --- [HANDLERS]

    public static func copies(ofBundleIdentifier identifier: String) async throws(ApplicationError) -> Listing {
        try await read(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)).listing
    }

    public static func opening(_ contentType: UTType) async throws(ApplicationError) -> Openers {
        try await openers(preferring: NSWorkspace.shared.urlForApplication(toOpen: contentType), among: NSWorkspace.shared.urlsForApplications(toOpen: contentType))
    }

    public static func opening(_ document: URL) async throws(ApplicationError) -> Openers {
        try await blocking { () throws(ApplicationError) in try requireReachable([document]) }
        return try await openers(preferring: NSWorkspace.shared.urlForApplication(toOpen: document), among: NSWorkspace.shared.urlsForApplications(toOpen: document))
    }

    public func makeDefault(for contentType: UTType) async throws(ApplicationError) {
        try await ApplicationError.catching { try await NSWorkspace.shared.setDefaultApplication(at: url, toOpen: contentType) }
    }

    public func makeDefault(forURLsWithScheme scheme: String) async throws(ApplicationError) {
        try await ApplicationError.catching { try await NSWorkspace.shared.setDefaultApplication(at: url, toOpenURLsWithScheme: scheme) }
    }

    static func openers(preferring preferred: URL?, among suitable: [URL]) async throws(ApplicationError) -> Openers {
        let found = try await read([preferred].compactMap(\.self) + suitable)
        return Openers(defaultURL: preferred.map { url in found.mappings[url] ?? url }, listing: found.listing)
    }
}

extension FileEvent.Flags {
    fileprivate var changesApplications: Bool {
        !isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed, .itemCloned, .itemFinderInfoMod])
            || contains(.itemIsSymlink) && !isDisjoint(with: [.itemModified, .itemXattrMod, .itemInodeMetaMod])
    }
}
