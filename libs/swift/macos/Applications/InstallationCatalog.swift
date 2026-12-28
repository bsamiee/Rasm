internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
internal import Synchronization
internal import System
public import UniformTypeIdentifiers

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
    }

    public struct SearchConfiguration: Equatable, Sendable {
        public let includesRunningApplications: Bool
        public let bufferCapacity: Int
        public let fileEventLatency: Duration

        public init(includesRunningApplications: Bool = true, bufferCapacity: Int = 1, fileEventLatency: Duration = .zero) {
            self.includesRunningApplications = includesRunningApplications
            self.bufferCapacity = max(1, bufferCapacity)
            self.fileEventLatency = max(.zero, fileEventLatency)
        }
    }
}

private struct Held: Sendable {
    let stamp: (directory: Duration, information: Duration)?
    let read: Result<Installation, ApplicationError>
}

extension Held {
    fileprivate init(reading bundle: URL, at stamp: (directory: Duration, information: Duration)) {
        read = Result { () throws(ApplicationError) in try Installation(resolvedDirectory: bundle) }
        self.stamp = read[case: \.success].map { _ in stamp }
    }
}

private let catalog = Mutex<[URL: Held]>([:])

private struct DidUpdateMessage<Subject>: NotificationCenter.AsyncMessage {
    static var name: Notification.Name { .NSMetadataQueryDidUpdate }

    static func makeMessage(_: Notification) -> Self? { Self() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @MainActor public static func search(named name: String? = nil, in scope: SearchScope = .computer, configuration: SearchConfiguration = .init()) -> some AsyncSequence<Listing, Never> & Sendable {
        let bufferCapacity = configuration.bufferCapacity
        let (listings, continuation) = AsyncStream<Listing>.makeStream(bufferingPolicy: .bufferingNewest(bufferCapacity))
        let following = Task { @MainActor in
            let (searchScopes, roots): ([URL], [URL]) =
                switch scope {
                case .computer: ([], FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask))
                case .directories(let directories): (directories, directories)
                }
            let query = NSMetadataQuery()
            let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
            let (changes, changed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(bufferCapacity))
            let indexing = NotificationCenter.default.addObserver(of: query, for: DidUpdateMessage<NSMetadataQuery>.self) { _ in changed.yield() }
            let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { _, change in
                func membership(_ applications: [NSRunningApplication]?) -> Set<URL> { Set((applications ?? []).lazy.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)) }
                _ = configuration.includesRunningApplications && membership(change.oldValue) != membership(change.newValue) ? changed.yield() : nil
            }
            var gathering = NotificationCenter.default.messages(of: query, for: .didFinishGathering, bufferSize: bufferCapacity).makeAsyncIterator()
            let named = name.map { name in NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name) }
            query.predicate = named.map { named in NSCompoundPredicate(andPredicateWithSubpredicates: [applications, named]) } ?? applications
            query.searchScopes = searchScopes
            query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
            query.operationQueue = .main
            let started: Bool? = scope == .directories([]) ? nil : query.start()
            let files = FileEvent.events(of: roots, latency: configuration.fileEventLatency)
            defer {
                observation.invalidate()
                NotificationCenter.default.removeObserver(indexing)
                changed.finish()
                files.cancel()
                (started == true ? query.stop : nil)?()
                continuation.finish()
            }
            _ = await started == true ? gathering.next(isolation: #isolation) : nil
            let initialFailures: [Listing.Unreadable] = started == false ? [Listing.Unreadable(url: nil, failure: .refused)] : []
            let deliveries = merge(
                changes.map { _ in (filesChanged: false, failures: [Listing.Unreadable]()) },
                files.results().compactMap { change -> (filesChanged: Bool, failures: [Listing.Unreadable])? in
                    switch change {
                    case .success(let batch)
                    where batch.needsRescan
                        || batch.events.contains(where: { event in
                            event.url == infoPlist(in: event.url.deletingLastPathComponent().deletingLastPathComponent())
                                || event.flags.contains(.itemIsDir) && !event.flags.isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed])
                        }):
                        (true, [])
                    case .success: nil
                    case .failure(let failure): (true, [Listing.Unreadable(url: nil, failure: ApplicationError.file(failure))])
                    }
                })
            let initial = roots.isEmpty ? [(filesChanged: true, failures: [Listing.Unreadable]())] : []
            let unread: [Result<URL, Listing.Unreadable>]? = nil
            _ = await chain(initial.async, deliveries).reduce(into: unread) { @MainActor @Sendable held, change in
                held = change.filesChanged ? await applicationsOnDisk(in: roots) : held
                switch held {
                case let disk?:
                    let indexed = started == true ? indexedApplications(in: query) : []
                    let running: [URL] = (configuration.includesRunningApplications ? RunningApplication.listed : []).filter { application in
                        !application.isTerminated && application.activationPolicy == .regular && application.bundleIdentifier != nil
                    }.compactMap(\.bundleURL)
                    let listing = await read(indexed + disk.compactMap { $0[case: \.success] } + running)
                    continuation.yield(
                        Listing(
                            installations: listing.installations.filter { installation in name.map(installation.isNamed) ?? true },
                            unreadable: initialFailures + change.failures + disk.compactMap { $0[case: \.failure] } + listing.unreadable))
                case nil: ()
                }
            }
        }
        continuation.onTermination = { _ in following.cancel() }
        return listings.removeDuplicates()
    }

    @MainActor private static func indexedApplications(in query: NSMetadataQuery) -> [URL] {
        query.disableUpdates()
        defer { query.enableUpdates() }
        return (0..<query.resultCount).compactMap { index in
            (query.value(ofAttribute: NSMetadataItemPathKey, forResultAt: index) as? String).map { path in URL(filePath: path, directoryHint: .isDirectory) }
        }
    }

    @concurrent static func applicationsOnDisk(in roots: [URL]) async -> [Result<URL, Listing.Unreadable>] {
        roots.flatMap { root -> [Result<URL, Listing.Unreadable>] in
            let keys: Set<URLResourceKey> = [.contentTypeKey]
            let refused = Mutex<[Listing.Unreadable]>([])
            let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) { url, error in
                refused.withLock { failures in failures.append(Listing.Unreadable(url: url, failure: ApplicationError(error))) }
                return true
            }
            let found: [Result<URL, Listing.Unreadable>]? = entries.map { entries in
                Array(
                    entries.lazy.prefix { _ in !Task.isCancelled }.compactMap { entry -> Result<URL, Listing.Unreadable>? in
                        (entry as? URL).flatMap { candidate in
                            switch Result(catching: { try candidate.resourceValues(forKeys: keys).contentType }) {
                            case .success(let type) where type?.conforms(to: .applicationBundle) == true: .success(candidate)
                            case .success: nil
                            case .failure(let error): .failure(Listing.Unreadable(url: candidate, failure: ApplicationError(error)))
                            }
                        }
                    })
            }
            return (found ?? [.failure(Listing.Unreadable(url: root, failure: .refused))]) + refused.withLock(\.self).map(Result.failure)
        }
    }

    public static func copies(ofBundleIdentifier identifier: String) async -> Listing { await read(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)) }

    public static func opening(_ contentType: UTType) async -> Listing { await read(NSWorkspace.shared.urlsForApplications(toOpen: contentType)) }

    public func makeDefault(for contentType: UTType) async throws(ApplicationError) {
        try await ApplicationError.catching { try await NSWorkspace.shared.setDefaultApplication(at: url, toOpen: contentType) }
    }

    public func makeDefault(forURLsWithScheme scheme: String) async throws(ApplicationError) {
        try await ApplicationError.catching { try await NSWorkspace.shared.setDefaultApplication(at: url, toOpenURLsWithScheme: scheme) }
    }

    public static func opening(_ document: URL) async throws(ApplicationError) -> Openers {
        _ = try document.isFileURL ? ApplicationError.catching { try document.checkResourceIsReachable() } : true
        let preferred = NSWorkspace.shared.urlForApplication(toOpen: document)
        let defaultURL = preferred.map { url in (try? resolvedBundle(url)) ?? url }
        let listing = await read([preferred].compactMap(\.self) + NSWorkspace.shared.urlsForApplications(toOpen: document))
        return Openers(defaultURL: defaultURL, listing: listing)
    }

    @concurrent private static func read(_ candidates: [URL]) async -> Listing {
        let resolved: [Result<URL, Listing.Unreadable>] = candidates.uniqued().map { candidate in
            Result { () throws(ApplicationError) in try resolvedBundle(candidate) }.mapError { failure in Listing.Unreadable(url: candidate, failure: failure) }
        }
        let bundles = Array(resolved.compactMap { $0[case: \.success] }.uniqued())
        let kept = catalog.withLock(\.self)
        let reads = await bundles.concurrentMap { bundle -> (bundle: URL, held: Held)? in
            let stamp = Result { () throws(ApplicationError) -> (directory: Duration, information: Duration)? in
                try ApplicationError.catching { try bundle.ifPresent { try (Duration(bundle.filePath.stat().st_ctim), Duration(infoPlist(in: bundle).filePath.stat().st_mtim)) } }
            }
            return switch (stamp, kept[bundle]) {
            case (.success(nil), _): nil
            case (.success(let stamp?), let reused?) where reused.stamp.map({ $0 == stamp }) == true: (bundle, reused)
            case (.success(let stamp?), _): (bundle, Held(reading: bundle, at: stamp))
            case (.failure(let failure), _): (bundle, Held(stamp: nil, read: .failure(failure)))
            }
        }.compacted()
        catalog.withLock { held in
            bundles.forEach { bundle in held[bundle] = nil }
            held.merge(reads.map { read in (read.bundle, read.held) }) { _, latest in latest }
        }
        return Listing(
            installations: reads.compactMap { read in read.held.read[case: \.success] },
            unreadable: resolved.compactMap { $0[case: \.failure] }
                + reads.compactMap { read in read.held.read[case: \.failure].map { failure in Listing.Unreadable(url: read.bundle, failure: failure) } })
    }
}
