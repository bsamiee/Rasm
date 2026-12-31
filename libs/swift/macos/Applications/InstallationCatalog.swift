internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
internal import Synchronization
internal import System
public import UniformTypeIdentifiers

// --- [VALUES] --------------------------------------------------------------------------

private let catalog = Mutex<[URL: Installation]>([:])

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    public struct Listing: Encodable, Equatable, Sendable {
        public struct Unreadable: Encodable, Equatable, Error {
            public let url: URL?
            public let failure: ApplicationError
        }

        public let installations: [Installation]
        public let unreadable: [Unreadable]

        public func filter(_ isIncluded: (Installation) -> Bool) -> Self { Self(installations: installations.filter(isIncluded), unreadable: unreadable) }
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

    @MemberwiseInit(.public) public struct SearchConfiguration: Equatable, Sendable {
        public var includesRunningApplications = true
        public var bufferCapacity = 1
        public var fileEventLatency: Duration = .zero
    }
}

private struct DidUpdateMessage<Subject>: NotificationCenter.AsyncMessage {
    static var name: Notification.Name { .NSMetadataQueryDidUpdate }

    static func makeMessage(_: Notification) -> Self? { Self() }
}

@MainActor private final class ApplicationQuery {
    let changes: AsyncStream<Void>
    let gathered = Deferred<Void, Never>()
    private let name: String?
    private let includesRunning: Bool
    private let query = NSMetadataQuery()
    private let observations: [NotificationCenter.ObservationToken]
    private var failures: [Installation.Listing.Unreadable] = []

    init(named name: String?, in scope: Installation.SearchScope, includingRunningApplications includesRunning: Bool) {
        (self.name, self.includesRunning) = (name, includesRunning)
        let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
        let named = name.map { name in NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name) }
        query.predicate = named.map { named in NSCompoundPredicate(andPredicateWithSubpredicates: [applications, named]) } ?? applications
        query.searchScopes = scope == .computer ? [] : scope.roots
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
        query.valueListAttributes = [NSMetadataItemPathKey]
        query.operationQueue = .main
        let (changes, changed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.changes = changes
        observations = [
            NotificationCenter.default.addObserver(of: query, for: .didFinishGathering) { [gathered] _ in
                gathered.resolve()
                changed.yield()
            }, NotificationCenter.default.addObserver(of: query, for: DidUpdateMessage<NSMetadataQuery>.self) { _ in changed.yield() }
        ]
        failures = scope == .directories([]) || query.start() ? [] : [.init(url: nil, failure: .refused)]
        (query.isStarted ? nil : gathered)?.resolve()
    }

    isolated deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
        query.stop()
    }

    var running: [URL] {
        (includesRunning ? RunningApplication.listed : []).filter { application in !application.isTerminated && application.activationPolicy == .regular && application.bundleIdentifier != nil }
            .compactMap(\.bundleURL)
    }

    private var indexed: [URL] {
        query.disableUpdates()
        defer { query.enableUpdates() }
        return (0..<query.resultCount).compactMap { index in
            (query.value(ofAttribute: NSMetadataItemPathKey, forResultAt: index) as? String).map { path in URL(filePath: path, directoryHint: .isDirectory) }
        }
    }

    func listing(with disk: [Result<URL, Installation.Listing.Unreadable>], reporting failure: Installation.Listing.Unreadable? = nil) async throws(ApplicationError) -> Installation.Listing {
        failures += [failure].compactMap(\.self)
        let found = try await Installation.read(indexed + disk.compactMap { $0[case: \.success] } + running).listing
        let listing = Installation.Listing(installations: found.installations, unreadable: failures + disk.compactMap { $0[case: \.failure] } + found.unreadable)
        return name.map { name in listing.filter { installation in installation.isNamed(name) } } ?? listing
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @concurrent fileprivate static func read(_ candidates: [URL]) async throws(ApplicationError) -> (listing: Listing, resolved: [Result<URL, Listing.Unreadable>]) {
        @Sendable func reading<Value: Sendable>(_ url: URL, _ read: @Sendable () throws(ApplicationError) -> Value) async -> Result<Value, Listing.Unreadable> {
            await Result { () async throws(ApplicationError) in try await blocking(read) }.mapError { failure in Listing.Unreadable(url: url, failure: failure) }
        }
        let resolved = await Array(candidates.uniqued()).concurrentMap { candidate in await reading(candidate) { () throws(ApplicationError) in try resolvedBundle(candidate) } }
        let bundles = Array(resolved.compactMap { $0[case: \.success] }.uniqued())
        let kept = catalog.withLock(\.self)
        let reads = await bundles.concurrentMap { bundle in
            await reading(bundle) { () throws(ApplicationError) in
                let held = kept[bundle].flatMap { installation in installation.isCurrent ? installation : nil }
                let isPresent = try ApplicationError.catching(bundle.status(), as: ApplicationError.file) != nil
                return try held == nil && isPresent ? Self(resolvedDirectory: bundle) : held
            }
        }
        try ApplicationError.checkCancellation()
        let available = reads.compactMap { $0[case: \.success].flatMap(\.self) }
        catalog.withLock { held in
            bundles.forEach { bundle in held[bundle] = nil }
            available.forEach { held[$0.url] = $0 }
        }
        return (Listing(installations: available, unreadable: resolved.compactMap { $0[case: \.failure] } + reads.compactMap { $0[case: \.failure] }), resolved)
    }

    // --- [SEARCH]

    @MainActor public static func listing(named name: String? = nil, in scope: SearchScope = .computer, includingRunningApplications: Bool = true) async throws(ApplicationError) -> Listing {
        let query = ApplicationQuery(named: name, in: scope, includingRunningApplications: includingRunningApplications)
        async let disk = applicationsOnDisk(in: scope.roots)
        _ = await query.gathered.outcome()
        return try await query.listing(with: disk)
    }

    @MainActor public static func search(named name: String? = nil, in scope: SearchScope = .computer, configuration: SearchConfiguration = .init()) -> some AsyncSequence<Listing, Never> & Sendable {
        let (listings, continuation) = AsyncStream<Listing>.makeStream(bufferingPolicy: .bufferingNewest(max(1, configuration.bufferCapacity)))
        let following = Task { @MainActor in
            let query = ApplicationQuery(named: name, in: scope, includingRunningApplications: configuration.includesRunningApplications)
            let roots = scope.roots
            let watchers = roots.isEmpty ? [] : [FileEvent.events(of: roots, latency: max(.zero, configuration.fileEventLatency))]
            defer {
                watchers.forEach { watcher in watcher.cancel() }
                continuation.finish()
            }
            let index = chain([()].async, query.changes).map { _ -> (rescans: Bool, failure: Listing.Unreadable?) in (false, nil) }
            let launches = RunningApplication.listingChanges().readings { @MainActor in Set(query.running) }.map { _ -> (rescans: Bool, failure: Listing.Unreadable?) in (false, nil) }
            let files = watchers.async.flatMap { watcher in watcher.results() }.compactMap { change -> (rescans: Bool, failure: Listing.Unreadable?)? in
                switch change {
                case .success(let batch): batch.needsRescan || batch.events.contains(where: \.changesApplications) ? (true, nil) : nil
                case .failure(let failure): (true, Listing.Unreadable(url: nil, failure: .file(failure)))
                }
            }
            var disk: [Result<URL, Listing.Unreadable>]? = roots.isEmpty ? [] : nil
            var isObserved = true
            try? await merge(index, launches, files).forEach { change async throws(ApplicationError) in
                isObserved = isObserved && change.failure == nil
                disk = await change.rescans || !isObserved ? applicationsOnDisk(in: roots) : disk
                switch disk {
                case let disk? where query.gathered.isResolved: continuation.yield(try await query.listing(with: disk, reporting: change.failure))
                default: ()
                }
            }
        }
        continuation.onTermination = { _ in following.cancel() }
        return listings.removeDuplicates { earlier, later in !Task.isCancelled && earlier == later }.prefix { _ in !Task.isCancelled }
    }

    @concurrent static func applicationsOnDisk(in roots: [URL]) async -> [Result<URL, Listing.Unreadable>] {
        roots.flatMap { root in
            var refused: [Result<URL, Listing.Unreadable>] = []
            let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) { url, error in
                refused.append(.failure(Listing.Unreadable(url: url, failure: ApplicationError(error))))
                return true
            }
            let bundles = entries?.lazy.prefix { _ in !Task.isCancelled }.compactMap { entry in entry as? URL }.filter { $0.pathExtension == UTType.applicationBundle.preferredFilenameExtension }
            let found: [Result<URL, Listing.Unreadable>] = bundles.map { bundles in bundles.map(Result.success) } ?? [.failure(Listing.Unreadable(url: root, failure: .refused))]
            return found + refused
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

    private static func openers(preferring preferred: URL?, among suitable: [URL]) async throws(ApplicationError) -> Openers {
        let (listing, resolved) = try await read([preferred].compactMap(\.self) + suitable)
        return Openers(defaultURL: preferred.map { url in resolved.first?[case: \.success] ?? url }, listing: listing)
    }
}

extension FileEvent {
    fileprivate var changesApplications: Bool {
        let moves = !flags.isDisjoint(with: [.itemIsDir, .itemIsSymlink]) && !flags.isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed])
        let isExecutable = path.removingLastComponent().lastComponent == "MacOS"
        return moves || isExecutable || path.extension.map(["app", "plist", "lproj", "strings", "loctable"].contains) == true
    }
}
