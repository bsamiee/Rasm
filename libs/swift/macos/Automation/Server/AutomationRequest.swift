internal import Errors
internal import AppKit
internal import AppleEvents
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
internal import Diagnostics
internal import Encoding
internal import Foundation
internal import Host
internal import OrderedCollections
internal import Processes
internal import RPC
internal import Synchronization
internal import System

// --- [MODELS] --------------------------------------------------------------------------

struct ServerClaim: Codable, Hashable, Sendable {
    static let infoKey = "AutomationServerClaim"

    let prefixes: [String]
    let server: String
    let scope: String

    var predicate: NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: prefixes.map { prefix in NSPredicate(format: "%K BEGINSWITH %@", NSMetadataItemCFBundleIdentifierKey, prefix) })
    }

    func matches(_ application: NSRunningApplication) -> Bool {
        application.bundleIdentifier.map { identifier in prefixes.contains(where: identifier.hasPrefix) } ?? false
    }
}

private struct ClaimedInstallation: Encodable, Sendable {
    private enum CodingKeys: CodingKey { case claim }

    let installation: Installation
    let claim: ServerClaim?

    init(_ installation: Installation) throws(DomainError<ApplicationReason>) {
        self.installation = installation
        claim = try installation.infoPlistValue(ServerClaim.self, forKey: ServerClaim.infoKey)
    }

    func encode(to encoder: any Encoder) throws {
        try installation.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(claim, forKey: .claim)
    }
}

private struct ClaimedListing: Encodable, Sendable {
    let installations: [ClaimedInstallation]
    let unreadable: [EncodedError]

    init(_ listing: Installation.Listing) {
        let reads = listing.installations.map { installation in
            Result { () throws(DomainError<ApplicationReason>) in try ClaimedInstallation(installation) }
        }
        installations = reads.compactMap { $0[case: \.success] }
        unreadable = (listing.unreadable + reads.compactMap { $0[case: \.failure] })
            .map { EncodedError(error: $0, search: .nest) }
    }
}

enum AutomationRequest: Decodable, Sendable {
    struct Application: Decodable, Sendable {
        let url: URL
        let instance: ProcessInstance?
    }

    struct DiagnosticLookback: RawRepresentable, Decodable, Sendable {
        let rawValue: Double

        init?(rawValue: Double) {
            guard rawValue > 0, rawValue < Duration.seconds(Int64.max) / .milliseconds(1) else { return nil }
            self.rawValue = rawValue
        }

        var duration: Duration { .milliseconds(rawValue) }
    }

    case subscribe
    case installations(name: String)
    case installation(url: URL)
    case pasteboard(content: Bool)
    case watch(instance: ProcessInstance, mode: ApplicationSession.ObservationMode)
    case release(instance: ProcessInstance)
    case interface(instance: ProcessInstance, scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers?)
    case intern(instance: ProcessInstance, locators: [Locator])
    case installationsOpening(document: URL)
    case launch(url: URL, documents: [URL], arguments: [String], environment: [String: String], new: Bool, opening: [String: AppleEventValue])
    case act(instance: ProcessInstance, steps: [ActionStep], record: Recording.Options?)
    case activate(instance: ProcessInstance)
    case quit(instance: ProcessInstance, mode: ApplicationSession.QuitMode)
    case dictionary(url: URL)
    case execute(instance: ProcessInstance, arguments: [String: AppleEventValue])
    case capture(instance: ProcessInstance, source: Capture.Source, longestSide: Capture.LongestSide?, mode: Capture.Mode)
    case screen(longestSide: Capture.LongestSide?)
    case scale(image: Data, longestSide: Capture.LongestSide)
    case diagnostics(application: Application?, folders: [LogLine.Folder], since: DiagnosticLookback?, limit: UInt, find: String?)
}

@TaggedEncodable
private enum Pushed: Sendable {
    case installations(ClaimedListing)
    case instances(read: EncodedResult<[RunningApplication.Snapshot]>)
    case changed(read: EncodedResult<InstanceEvent>)
    case observed(ApplicationSession.SessionSnapshot)
    case session(read: EncodedResult<LoginSession>)
}

private struct PortCacheEntry: Sendable {
    let at: ContinuousClock.Instant
    let launching: Bool
    let ports: Result<[in_port_t], Errno>
}

struct RequestPolicy: Sendable {
    var portCacheTTL: Duration = .seconds(2)
}

private struct ExecuteResult: Encodable, Sendable {
    let reply: AppleEventValue
    let written: EncodedResult<[URL]>
    let released: EncodedError?
}

private struct QuitResult: Encodable, Sendable {
    let state: InstanceState
    let released: EncodedError?
}

private struct CaptureResult<Frame: Encodable & Sendable>: Encodable, Sendable {
    let frames: [EncodedResult<Frame>]
    let restored: EncodedError?
}

private struct Scaled: Encodable, Sendable {
    let png: Data
    let width: Int
    let height: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AutomationRequest {
    func perform(
        claim: ServerClaim?,
        dictionaries: ScriptingDictionaries,
        sessions: SessionRegistry,
        observations: TurnQueue<ProcessInstance>,
        policy: RequestPolicy = RequestPolicy(),
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws -> RPCServer.Response {
        try Task.checkCancellation()
        let matching: @Sendable () -> NSPredicate = { claim?.predicate ?? NSPredicate(value: true) }
        let predicate = matching()
        switch self {
            case .subscribe:
                return await Self.subscribe(claim: claim, sessions: sessions, policy: policy)
            case .installations(let name):
                let named = NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name)
                let matched = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, named])
                let found = await Installation.search(matched, in: []).first(where: { _ in true })
                try Task.checkCancellation()
                guard let found else { throw DomainError<ApplicationReason>(subject: name, reason: .refused) }
                return .value(ClaimedListing(found))
            case .installation(let url):
                return try .value(ClaimedInstallation(Installation(at: url, matching: predicate)))
            case .pasteboard(let content):
                return try await .value(Pasteboard(.general, reading: content))
            case .watch(let process, let mode):
                let outcome = await Result {
                    try await observations.perform(for: process, cancellation: .shield) {
                        let session = try await sessions.resolve(process, matching: matching)
                        let usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
                        let powerAssertions = Result { () throws(DomainError<HostReason>) in try SystemSleep.assertions(of: process) }
                        let snapshot = try await RunningApplication.Snapshot(session.instance, state: session.current, language: session.language, usage: usage, powerAssertions: powerAssertions)
                        try Self.requireLive(process)
                        switch mode {
                            case .passive: await session.setPassive()
                            case .active: await session.setActive()
                        }
                        try Self.requireLive(process)
                        return snapshot
                    }
                }
                try Task.checkCancellation()
                return .value(try outcome.get())
            case .release(let process):
                try await observations.perform(for: process, cancellation: .shield) {
                    await sessions.release(process)
                }
                try Task.checkCancellation()
                return .value(nil)
            case .interface(let process, let scope, let known):
                return try await .value(sessions.resolve(process, matching: matching).interface(scope, known: known))
            case .intern(let process, let locators):
                return try await .value(sessions.resolve(process, matching: matching).intern(locators))
            case .installationsOpening(let document):
                return try await .value(ClaimedListing(Installation.opening(document, matching: predicate)))
            case .launch(let url, let documents, let arguments, let environment, let new, let opening):
                return try .stream(
                    NSWorkspace.shared.launchEvents(
                        Installation(at: url, matching: predicate),
                        in: dictionaries,
                        sessions: sessions,
                        opening: documents,
                        with: opening,
                        arguments: arguments,
                        environment: environment,
                        newInstance: new,
                    )
                    .map(\.self)
                )
            case .act(let process, let steps, let record):
                return try await .value(sessions.resolve(process, matching: matching).perform(steps: steps, record: record))
            case .activate(let process):
                return try await .value(sessions.resolve(process, matching: matching).activate())
            case .quit(let process, let mode):
                let result = try await sessions.resolve(process, matching: matching).quit(mode, dictionaries: dictionaries)
                return .value(QuitResult(state: result.state, released: result.released.map { EncodedError(error: $0, search: .nest) }))
            case .dictionary(let url):
                return try await .value(dictionaries.dictionary(of: Installation(at: url, matching: predicate)))
            case .execute(let process, let arguments):
                let result = try await sessions.resolve(process, matching: matching).execute(arguments: arguments, dictionaries: dictionaries)
                return .value(
                    ExecuteResult(
                        reply: result.reply,
                        written: EncodedResult(result.written),
                        released: result.released.map { EncodedError(error: $0, search: .nest) },
                    )
                )
            case .capture(let process, let source, let longestSide, .still(let annotations, let text)):
                let session = try await sessions.resolve(process, matching: matching)
                try LoginSession.require("capture")
                let captured = try await session.capture(source, longestSide: longestSide, annotations: annotations, recognizeText: text)
                return .value(
                    CaptureResult(
                        frames: captured.frames.map(EncodedResult.init),
                        restored: captured.restored.map { EncodedError(error: $0, search: .nest) },
                    )
                )
            case .capture(let process, let source, let longestSide, .recording(let keyFrameLimit, let duration, let movie)):
                let session = try await sessions.resolve(process, matching: matching)
                try LoginSession.require("recording")
                let recorded = await session.record(source, keyFrames: keyFrameLimit, longestSide: longestSide, movie: movie) {
                    (_: @escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) in
                    do {
                        try await clock.sleep(for: duration)
                    } catch is CancellationError {
                        throw DomainError<AutomationReason>(subject: "recording", reason: .cancelled)
                    } catch {
                        throw DomainError<AutomationReason>(subject: "recording", reason: .foundation(error as NSError))
                    }
                }
                try recorded.value.get()
                return try .value(
                    CaptureResult<Recording.KeyFrame>(
                        frames: recorded.frames.get().map { frame in EncodedResult(Result<Recording.KeyFrame, Never>.success(frame)) },
                        restored: recorded.restored.map { EncodedError(error: $0, search: .nest) },
                    )
                )
            case .screen(let longestSide):
                try LoginSession.require("capture")
                return try await .value(CaptureResult(frames: Capture.screen(longestSide: longestSide).map(EncodedResult.init), restored: nil))
            case .scale(let image, let longestSide):
                let scaled = try Capture.scale(image, longestSide: longestSide)
                return try .value(Scaled(png: Capture.png(of: scaled), width: scaled.width, height: scaled.height))
            case .diagnostics(let application, let folders, let since, let limit, let find):
                return try await .value(
                    sessions.diagnostics(
                        application: application.map { application in (application.url, application.instance) },
                        folders: folders,
                        since: since?.duration,
                        limit: Int(clamping: limit),
                        find: find,
                        matching: matching,
                    )
                )
        }
    }

    private static func subscribe(claim: ServerClaim?, sessions: SessionRegistry, policy: RequestPolicy) async -> RPCServer.Response {
        let claimed: @Sendable (NSRunningApplication) -> Bool = { application in claim.map { claim in claim.matches(application) } ?? true }
        let listings = await Installation.search(claim?.predicate ?? NSPredicate(value: true), in: FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask)).map { listing in
            [Pushed.installations(ClaimedListing(listing))]
        }
        let followed = sessions.updates(for: claimed)
        let portCache: Mutex<[ProcessInstance: PortCacheEntry]> = Mutex([:])
        let instances = sessions.states(of: claimed, following: followed).map { states -> [Pushed] in
            let snapshots = Result { () throws(DomainError<AutomationReason>) -> [RunningApplication.Snapshot] in
                let listed = try states.get()
                let now: ContinuousClock.Instant = .now
                let activeProcesses: Set<ProcessInstance> = Set(listed.keys.map(\.process))
                portCache.withLock { cache in cache = cache.filter { process, _ in activeProcesses.contains(process) } }
                return
                    try listed
                    .map { entry -> Result<RunningApplication.Snapshot, DomainError<AutomationReason>> in
                        Result { () throws(DomainError<AutomationReason>) in
                            let ports = Self.listeningPorts(for: entry.key.process, state: entry.value.state, at: now, cache: portCache, policy: policy)
                            return try RunningApplication.Snapshot(entry.key, state: entry.value.state, language: entry.value.language, listeningPorts: ports)
                        }
                    }
                    .filter { snapshot in snapshot[case: \.failure]?.reason != .absent }
                    .map { snapshot throws(DomainError<AutomationReason>) in try snapshot.get() }
            }
            return [Pushed.instances(read: EncodedResult(snapshots))]
        }
        let reports = sessions.reports(from: followed).map { batch -> [Pushed] in
            let changes: [Pushed] = batch.events.compactMap { event in
                switch event.map(\.isPushed) {
                    case .success(false): nil
                    case .success(true), .failure: .changed(read: EncodedResult(event))
                }
            }
            return changes + batch.observations.map(Pushed.observed)
        }
        let loginSessions = LoginSession.changes(from: sessions).map { session in [Pushed.session(read: EncodedResult(session))] }
        let pushed = merge(merge(listings, instances), merge(reports, loginSessions))
        return .chunks(pushed.map { batch in batch as [any Encodable & Sendable] })
    }

    private static func listeningPorts(
        for process: ProcessInstance,
        state: InstanceState,
        at now: ContinuousClock.Instant,
        cache: borrowing Mutex<[ProcessInstance: PortCacheEntry]>,
        policy: RequestPolicy,
    ) -> Result<[in_port_t], Errno> {
        switch state {
            case .running(let activity):
                if let cached = cache.withLock({ entries -> Result<[in_port_t], Errno>? in
                    guard let stored = entries[process], stored.launching == activity.isLaunching, stored.at.duration(to: now) < policy.portCacheTTL else { return nil }
                    return stored.ports
                }) {
                    return cached
                }
                let fresh = Result { () throws(Errno) -> [in_port_t] in try process.listeningPorts() }
                cache.withLock { entries in entries[process] = PortCacheEntry(at: now, launching: activity.isLaunching, ports: fresh) }
                return fresh
            case .failed, .exited:
                return .success([])
        }
    }

    private static func requireLive(_ process: ProcessInstance) throws(DomainError<AutomationReason>) {
        switch Result(catching: { () throws(Errno) in try ProcessInstance(of: process.pid) }) {
            case .success(let current) where current == process: break
            case .success, .failure(.noSuchProcess): throw DomainError<AutomationReason>(subject: process.rawValue, reason: .absent)
            case .failure(let error): throw DomainError<AutomationReason>(subject: process.rawValue, reason: .system(error))
        }
    }
}
