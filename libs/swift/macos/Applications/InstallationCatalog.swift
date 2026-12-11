internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
package import Errors
internal import Files
package import Foundation
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

private struct ModificationStamp: Equatable, Sendable {
    let directory: Date
    let plist: Date
}

private struct HeldInstallation: Sendable {
    let modified: ModificationStamp?
    let read: Result<Installation, DomainError<ApplicationReason>>
}

private struct DidUpdateMessage: NotificationCenter.AsyncMessage {
    typealias Subject = NSMetadataQuery

    static var name: Notification.Name { .NSMetadataQueryDidUpdate }

    static func makeMessage(_: Notification) -> Self? { Self() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    @MainActor
    package static func search(_ predicate: NSPredicate, in directories: [URL]) -> some AsyncSequence<Listing, Never> & Sendable {
        let (listings, continuation) = AsyncStream<Listing>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let following = Task { @MainActor in
            defer { continuation.finish() }
            let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
            let query = NSMetadataQuery()
            query.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [applications, metadataQueryPredicate(for: predicate, within: applications)])
            query.searchScopes = directories
            query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
            query.operationQueue = .main
            var gathered = NotificationCenter.default.messages(of: query, for: .didFinishGathering, bufferSize: 1).makeAsyncIterator()
            guard query.start() else { return }
            defer { query.stop() }
            guard await gathered.next(isolation: #isolation) != nil else { return }
            let (workspaceChanges, workspaceChanged) = AsyncStream<DomainError<ApplicationReason>?>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { _, change in
                if [change.oldValue, change.newValue].compactMap(\.self).joined().contains(where: { application in application.activationPolicy == .regular }) {
                    workspaceChanged.yield(nil)
                }
            }
            defer {
                observation.invalidate()
                workspaceChanged.finish()
            }
            let fileEvents = FileEvent.events(of: directories).compactMap { delivery -> DomainError<ApplicationReason>?? in
                switch delivery {
                    case .success(.events(let batch, _)):
                        let relevant = batch.contains { event in
                            let moved: Bool = event.flags.contains(.itemIsDir) && !event.flags.isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed])
                            let plist: Bool = event.url.pathComponents.suffix(2).elementsEqual(["Contents", "Info.plist"])
                            return event.mustScanSubDirs || plist || moved && directories.contains(event.url.deletingLastPathComponent())
                        }
                        return relevant ? .some(nil) : nil
                    case .success(.fresh), .success(.resumed):
                        return nil
                    case .failure(let failure):
                        return .some(DomainError<ApplicationReason>(subject: failure.subject, reason: .file(failure)))
                }
            }
            let queryUpdates = NotificationCenter.default.messages(of: query, for: DidUpdateMessage.self, bufferSize: 1).map { _ in DomainError<ApplicationReason>?.none }
            let updates = merge(queryUpdates, fileEvents, workspaceChanges)
            var held: [URL: HeldInstallation] = [:]
            for await update in chain([DomainError<ApplicationReason>?.none].async, updates) {
                let watchFailures: [DomainError<ApplicationReason>] = update.map { failure in [failure] } ?? []
                query.disableUpdates()
                let indexed = (0..<query.resultCount).map { index -> Result<URL, DomainError<ApplicationReason>> in
                    let item = query.result(at: index) as? NSMetadataItem
                    let path: String? = item?.value(forAttribute: NSMetadataItemPathKey) as? String
                    let name: String? = item?.value(forAttribute: NSMetadataItemDisplayNameKey) as? String
                    let subject: String = name.map { name in "Spotlight path of \(name)" } ?? "Spotlight item path"
                    return path.map { path in .success(URL(filePath: path, directoryHint: .isDirectory)) } ?? .failure(DomainError<ApplicationReason>(subject: subject, reason: .absent))
                }
                query.enableUpdates()
                let bundles: [URL] = indexed.compactMap { result in result[case: \.success] }
                let running: [URL] =
                    NSWorkspace.shared.runningApplications
                    .filter { application in
                        application.activationPolicy == .regular
                            && matches(predicate, bundleIdentifier: application.bundleIdentifier, displayName: application.localizedName, bundle: application.bundleURL)
                    }
                    .compactMap(\.bundleURL)
                let (listing, reads) = await read(bundles + running, reusing: held)
                held = reads
                let matched: [Self] = listing.installations.filter { installation in
                    matches(predicate, bundleIdentifier: installation.identifier, displayName: installation.name, bundle: installation.url)
                }
                continuation.yield(Listing(installations: matched, unreadable: watchFailures + indexed.compactMap { result in result[case: \.failure] } + listing.unreadable))
            }
        }
        continuation.onTermination = { _ in following.cancel() }
        return listings.removeDuplicates()
    }

    package static func opening(_ document: URL, matching predicate: NSPredicate = NSPredicate(value: true)) async throws(DomainError<ApplicationReason>) -> Listing {
        let subject = document.isFileURL ? document.path(percentEncoded: false) : document.absoluteString
        if document.isFileURL { try verifyReachable(document, subject: subject) }
        let candidates = [NSWorkspace.shared.urlForApplication(toOpen: document)].compactMap(\.self) + NSWorkspace.shared.urlsForApplications(toOpen: document)
        let (listing, _) = await read(candidates)
        let matched = listing.installations.filter { installation in matches(predicate, bundleIdentifier: installation.identifier, displayName: installation.name, bundle: installation.url) }
        guard !matched.isEmpty else {
            throw DomainError<ApplicationReason>(
                subject: subject,
                reason: .unmatched(SearchError(subject: "application opening \(subject)", query: nil, candidates: listing.installations.map(\.name))),
            )
        }
        return Listing(installations: matched, unreadable: listing.unreadable)
    }

    private static func verifyReachable(_ document: URL, subject: String) throws(DomainError<ApplicationReason>) {
        do {
            _ = try document.checkResourceIsReachable()
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }

    @concurrent
    private static func read(_ candidates: [URL], reusing held: [URL: HeldInstallation] = [:]) async -> (listing: Listing, held: [URL: HeldInstallation]) {
        let resolved = candidates.uniqued().map { candidate in
            Result { () throws(DomainError<ApplicationReason>) in try resolvedBundle(candidate) }
        }
        let bundles = Array(resolved.compactMap { $0[case: \.success] }.uniqued())
        let reads = await withTaskGroup(of: (URL, HeldInstallation?).self) { group in
            for url in bundles {
                let kept = held[url]
                group.addTask {
                    let plist = url.appending(components: "Contents", "Info.plist")
                    let stamp: Result<ModificationStamp??, any Error> = Result {
                        try url.ifPresent {
                            let attributes = try url.resourceValues(forKeys: [.attributeModificationDateKey]).attributeModificationDate
                            let contents = try plist.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                            return attributes.flatMap { directory in contents.map { plist in ModificationStamp(directory: directory, plist: plist) } }
                        }
                    }
                    let entry: HeldInstallation? =
                        switch (stamp, kept) {
                            case (.success(nil), _):
                                nil
                            case (.success(.some(let stamp?)), let kept?) where kept.modified == stamp:
                                kept
                            case (.success(.some(let stamp)), _):
                                HeldInstallation(modified: stamp, read: Result { () throws(DomainError<ApplicationReason>) in try Self(resolvedDirectory: url) })
                            case (.failure(let error), _):
                                HeldInstallation(modified: nil, read: .failure(DomainError<ApplicationReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))))
                        }
                    return (url, entry)
                }
            }
            return Dictionary(uniqueKeysWithValues: await Array(group).compactMap { url, entry in entry.map { entry in (url, entry) } })
        }
        let ordered: [Result<Self, DomainError<ApplicationReason>>] = bundles.compactMap { url in reads[url]?.read }
        let unreadable: [DomainError<ApplicationReason>] = resolved.compactMap { $0[case: \.failure] } + ordered.compactMap { $0[case: \.failure] }
        return (Listing(installations: ordered.compactMap { $0[case: \.success] }, unreadable: unreadable), reads)
    }

    private static func metadataQueryPredicate(for predicate: NSPredicate, within candidates: NSPredicate, negated: Bool = false) -> NSPredicate {
        let compound = predicate as? NSCompoundPredicate
        let inner: Bool = negated != (compound?.compoundPredicateType == .not)
        let subpredicates = (compound?.subpredicates ?? []).compactMap { subpredicate in (subpredicate as? NSPredicate).map { metadataQueryPredicate(for: $0, within: candidates, negated: inner) } }
        let queried: Bool =
            (predicate as? NSComparisonPredicate).map { comparison in
                let right: NSExpression = comparison.rightExpression
                let constant: Any? = right.expressionType == .constantValue ? right.constantValue : nil
                let operands: Bool = [.keyPath, .anyKey].contains(comparison.leftExpression.expressionType) && (constant is String || constant is NSNumber || constant is Date)
                return operands && ![.matches, .customSelector, .between, .in].contains(comparison.predicateOperatorType)
            } ?? false
        return switch (compound?.compoundPredicateType, subpredicates.first, subpredicates.count) {
            case (.not, let subpredicate?, _): NSCompoundPredicate(notPredicateWithSubpredicate: subpredicate)
            case (.and, _, 0): candidates
            case (.or, _, 0): NSCompoundPredicate(notPredicateWithSubpredicate: candidates)
            case (_?, let subpredicate?, 1): subpredicate
            case (let type?, _, _): NSCompoundPredicate(type: type, subpredicates: subpredicates)
            case (nil, _, _) where predicate == NSPredicate(value: true): candidates
            case (nil, _, _) where predicate == NSPredicate(value: false): NSCompoundPredicate(notPredicateWithSubpredicate: candidates)
            case (nil, _, _) where queried: predicate
            case (nil, _, _): negated ? NSCompoundPredicate(notPredicateWithSubpredicate: candidates) : candidates
        }
    }
}
