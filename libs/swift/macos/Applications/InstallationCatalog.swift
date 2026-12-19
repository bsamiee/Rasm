internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Encoding
internal import Files
package import Foundation
internal import Search
internal import System
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

extension Installation {
    package struct Listing: Encodable, Equatable, Sendable {
        package let installations: [Installation]
        package let unreadable: [ApplicationError]

        package init(installations: [Installation], unreadable: [ApplicationError]) { (self.installations, self.unreadable) = (installations, unreadable) }
    }

    package struct SearchConfiguration: Equatable, Sendable {
        package var bufferCapacity: Int
        package var fileEventLatency: Duration

        package init(bufferCapacity: Int = 1, fileEventLatency: Duration = .zero) {
            self.bufferCapacity = max(1, bufferCapacity)
            self.fileEventLatency = max(.zero, fileEventLatency)
        }
    }
}

private struct Held: Sendable {
    let stamp: (directory: Duration, information: Duration)?
    let read: Result<Installation, ApplicationError>
}

private struct DidUpdateMessage<Subject>: NotificationCenter.AsyncMessage {
    static var name: Notification.Name { .NSMetadataQueryDidUpdate }

    static func makeMessage(_: Notification) -> Self? { Self() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @MainActor package static func search(_ predicate: NSPredicate, in directories: [URL], configuration: SearchConfiguration = .init()) -> some AsyncSequence<Listing, Never> & Sendable {
        let bufferCapacity = configuration.bufferCapacity
        let (listings, continuation) = AsyncStream<Listing>.makeStream(bufferingPolicy: .bufferingNewest(bufferCapacity))
        let following = Task { @MainActor in
            let query = NSMetadataQuery()
            let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
            let updates = NotificationCenter.default.messages(of: query, for: DidUpdateMessage<NSMetadataQuery>.self, bufferSize: bufferCapacity)
            let (launches, launched) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(bufferCapacity))
            let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { _, change in
                func membership(_ applications: [NSRunningApplication]?) -> Set<URL> { Set((applications ?? []).lazy.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)) }
                _ = membership(change.oldValue) != membership(change.newValue) ? launched.yield() : nil
            }
            var gathering = NotificationCenter.default.messages(of: query, for: .didFinishGathering, bufferSize: bufferCapacity).makeAsyncIterator()
            query.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [applications, spotlight(predicate, within: applications, unknown: applications)])
            query.searchScopes = directories
            query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
            query.operationQueue = .main
            let started = query.start()
            let roots = directories.isEmpty ? FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask) : directories
            let files = FileEvent.events(of: roots, latency: configuration.fileEventLatency)
            defer {
                observation.invalidate()
                launched.finish()
                files.cancel()
                (started ? query.stop : nil)?()
                continuation.finish()
            }
            _ = await started ? gathering.next(isolation: #isolation) : nil
            let initialFailures: [ApplicationError] = started ? [] : [.init(.refused)]
            let changes = merge(
                updates.map { _ in (filesChanged: false, failures: [ApplicationError]()) }, launches.map { _ in (filesChanged: false, failures: [ApplicationError]()) },
                files.compactMap { delivery -> (filesChanged: Bool, failures: [ApplicationError])? in
                    switch delivery {
                    case .success(.events(let batch, _))
                    where batch.contains(where: { event in
                        event.mustScanSubDirs || event.url == infoPlist(in: event.url.deletingLastPathComponent().deletingLastPathComponent())
                            || event.flags.contains(.itemIsDir) && !event.flags.isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed])
                    }): (true, [])
                    case .success(.fresh), .success(.resumed): (true, [])
                    case .success(.events): nil
                    case .failure(let failure): (true, [ApplicationError(.file(failure))])
                    }
                })
            let initial = roots.isEmpty ? [(filesChanged: true, failures: [ApplicationError]())] : []
            let cache = (catalog: [URL: Held](), disk: Optional<[Result<URL, ApplicationError>]>.none)
            _ = await chain(initial.async, changes).reduce(into: cache) { @MainActor @Sendable held, change in
                held.disk = change.filesChanged ? await applicationsOnDisk(in: roots) : held.disk
                switch held.disk {
                case let disk?:
                    let indexed = started ? indexedApplications(in: query) : []
                    let running: [URL] = NSWorkspace.shared.runningApplications.filter { application in
                        !application.isTerminated && application.activationPolicy == .regular && application.bundleIdentifier != nil && application.matches(predicate)
                    }.compactMap(\.bundleURL)
                    let (listing, reads) = await read(indexed + disk.compactMap { $0[case: \.success] } + running, reusing: held.catalog)
                    continuation.yield(
                        Listing(
                            installations: listing.installations.filter { installation in installation.matches(predicate) },
                            unreadable: initialFailures + change.failures + disk.compactMap { $0[case: \.failure] } + listing.unreadable))
                    held.catalog = reads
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

    @concurrent private static func applicationsOnDisk(in roots: [URL]) async -> [Result<URL, ApplicationError>] {
        roots.flatMap { root -> [Result<URL, ApplicationError>] in
            let keys: [URLResourceKey] = [.contentTypeKey]
            switch FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            case let entries?:
                return Array(
                    entries.lazy.prefix { _ in !Task.isCancelled }.compactMap { entry -> Result<URL, ApplicationError>? in
                        (entry as? URL).flatMap { candidate in
                            switch Result(catching: { try candidate.resourceValues(forKeys: Set(keys)).contentType }) {
                            case .success(let type) where type?.conforms(to: .applicationBundle) == true: .success(candidate)
                            case .success: nil
                            case .failure(let error): .failure(ApplicationError(error))
                            }
                        }
                    })
            case nil: return [.failure(.init(.refused))]
            }
        }
    }

    package static func opening(_ document: URL, matching predicate: NSPredicate = NSPredicate(value: true)) async throws(ApplicationError) -> Listing {
        let file = FilePath(document)
        let subject = file?.string ?? document.absoluteString
        let checkReachable: (() throws(ApplicationError) -> Void)? =
            file != nil ? { () throws(ApplicationError) in _ = try ApplicationError.catching { try document.checkResourceIsReachable() } } : nil
        try checkReachable?()
        let (listing, _) = await read([NSWorkspace.shared.urlForApplication(toOpen: document)].compactMap(\.self) + NSWorkspace.shared.urlsForApplications(toOpen: document))
        let matched = listing.installations.filter { installation in installation.matches(predicate) }
        return switch matched.first {
        case .some: Listing(installations: matched, unreadable: listing.unreadable)
        case nil: throw .init(.unmatched(SearchError(subject: "application opening \(subject)", candidates: listing.installations.map(\.name))))
        }
    }

    @concurrent private static func read(_ candidates: [URL], reusing kept: [URL: Held] = [:]) async -> (listing: Listing, held: [URL: Held]) {
        let resolved = candidates.uniqued().map { candidate in Result { () throws(ApplicationError) in try resolvedBundle(candidate) } }
        let bundles = Array(resolved.compactMap { $0[case: \.success] }.uniqued())
        let refreshed = await withTaskGroup(of: (bundle: URL, held: Held?).self) { group in
            bundles.forEach { bundle in
                group.addTask {
                    let stamp = Result { () throws(ApplicationError) -> (directory: Duration, information: Duration)? in
                        try ApplicationError.catching { try bundle.ifPresent { try (Duration(bundle.filePath.stat().st_ctim), Duration(infoPlist(in: bundle).filePath.stat().st_mtim)) } }
                    }
                    let held: Held? =
                        switch (stamp, kept[bundle]) {
                        case (.success(nil), _): nil
                        case (.success(let stamp?), let reused?) where reused.stamp.map({ $0 == stamp }) == true: reused
                        case (.success(let stamp?), _): Held(stamp: stamp, read: Result { () throws(ApplicationError) in try Self(resolvedDirectory: bundle) })
                        case (.failure(let failure), _): Held(stamp: nil, read: .failure(failure))
                        }
                    return (bundle, held)
                }
            }
            return await group.reduce(into: [URL: Held]()) { reads, read in reads[read.bundle] = read.held }
        }
        let ordered = bundles.compactMap { bundle in refreshed[bundle]?.read }
        return (Listing(installations: ordered.compactMap { $0[case: \.success] }, unreadable: resolved.compactMap { $0[case: \.failure] } + ordered.compactMap { $0[case: \.failure] }), refreshed)
    }

    private static func spotlight(_ predicate: NSPredicate, within candidates: NSPredicate, unknown: NSPredicate) -> NSPredicate {
        let compound: NSCompoundPredicate? =
            predicate as? NSCompoundPredicate
            ?? [NSPredicate(value: true): NSCompoundPredicate(andPredicateWithSubpredicates: []), NSPredicate(value: false): NSCompoundPredicate(orPredicateWithSubpredicates: [])][predicate]
        let subpredicates: [NSPredicate] = compound?.subpredicates as? [NSPredicate] ?? []
        let translated = { (unknown: NSPredicate) -> [NSPredicate] in subpredicates.map { subpredicate in spotlight(subpredicate, within: candidates, unknown: unknown) } }
        return switch (compound?.compoundPredicateType, subpredicates.count, predicate) {
        case (.and, 0, _): candidates
        case (.or, 0, _): NSCompoundPredicate(notPredicateWithSubpredicate: candidates)
        case (.and, 1, _), (.or, 1, _): translated(unknown)[0]
        case (.not, _, _): NSCompoundPredicate(type: .not, subpredicates: translated(NSCompoundPredicate(notPredicateWithSubpredicate: unknown)))
        case (let type?, _, _): NSCompoundPredicate(type: type, subpredicates: translated(unknown))
        case (nil, _, let comparison as NSComparisonPredicate)
        where [.keyPath, .anyKey].contains(comparison.leftExpression.expressionType) && comparison.rightExpression.expressionType == .constantValue
            && comparison.rightExpression.constantValue.map({ value in value is String || value is NSNumber || value is Date }) == true
            && ![.matches, .customSelector, .between, .in].contains(comparison.predicateOperatorType):
            comparison
        case (nil, _, _): unknown
        }
    }
}
