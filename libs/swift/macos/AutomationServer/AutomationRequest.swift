import AppKit
import AppleEvents
import Applications
import AsyncAlgorithms
import Automation
import CasePathsCore
import Diagnostics
import Encoding
import Host
import OrderedCollections
import Processes
import RPC
import Synchronization
import System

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
        guard let identifier = application.bundleIdentifier else { return false }
        return prefixes.contains { prefix in identifier.hasPrefix(prefix) }
    }
}

private struct ClaimedInstallation: Encodable, Sendable {
    private enum CodingKeys: CodingKey { case claim }

    let installation: Installation
    let claim: ServerClaim?

    init(_ installation: Installation) throws(ApplicationsFailure) {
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
    let unreadable: [ApplicationsFailure]

    init(_ listing: Installation.Listing) {
        let reads = listing.installations.map { installation in
            Result { () throws(ApplicationsFailure) in try ClaimedInstallation(installation) }
        }
        installations = reads.compactMap { $0[case: \.success] }
        unreadable = listing.unreadable + reads.compactMap { $0[case: \.failure] }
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

private enum Pushed: Encodable, Sendable {
    private enum CodingKeys: CodingKey {
        case read
    }

    case installations(ClaimedListing)
    case instances(read: EncodedResult<[Instance.Snapshot]>)
    case changed(read: EncodedResult<InstanceEvent>)
    case observed(ApplicationSession.SessionSnapshot)
    case session(read: EncodedResult<LoginSession>)

    func encode(to encoder: any Encoder) throws {
        switch self {
            case .installations(let listing):
                try encoder.encodeTag("installations")
                try listing.encode(to: encoder)
            case .instances(let read):
                var fields = try encoder.encodeTag("instances", keyedBy: CodingKeys.self)
                try fields.encode(read, forKey: .read)
            case .changed(let read):
                var fields = try encoder.encodeTag("changed", keyedBy: CodingKeys.self)
                try fields.encode(read, forKey: .read)
            case .observed(let snapshot):
                try encoder.encodeTag("observed")
                try snapshot.encode(to: encoder)
            case .session(let read):
                var fields = try encoder.encodeTag("session", keyedBy: CodingKeys.self)
                try fields.encode(read, forKey: .read)
        }
    }
}

private struct PortCacheEntry: Sendable {
    let at: ContinuousClock.Instant
    let launching: Bool
    let ports: Result<[in_port_t], Errno>
}

private struct ExecuteResult: Encodable, Sendable {
    let reply: AppleEventValue
    let written: EncodedResult<[URL]>
    let released: AutomationError?
}

private struct QuitResult: Encodable, Sendable {
    let state: InstanceState
    let released: AutomationError?
}

private struct CaptureResult<Frame: Encodable & Sendable>: Encodable, Sendable {
    let frames: [EncodedResult<Frame>]
    let restored: AutomationError?
}

private struct Scaled: Encodable, Sendable {
    let png: Data
    let width: Int
    let height: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AutomationRequest {
    private static let portCacheTTL: Duration = .seconds(2)

    func perform(claim: ServerClaim?, dictionaries: ScriptingDictionaries, sessions: SessionRegistry, observations: ObservationRequests) async throws -> RPCServer.Response {
        try Task.checkCancellation()
        let matching: @Sendable () -> NSPredicate = { claim?.predicate ?? NSPredicate(value: true) }
        let predicate = matching()
        switch self {
            case .subscribe:
                let claimed: @Sendable (NSRunningApplication) -> Bool = { application in claim.map { claim in claim.matches(application) } ?? true }
                let listings = await Installation.search(predicate, in: FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask)).map { listing in
                    [Pushed.installations(ClaimedListing(listing))]
                }
                let followed = sessions.updates(for: claimed)
                let portCache: Mutex<[ProcessInstance: PortCacheEntry]> = Mutex([:])
                let instances = sessions.states(of: claimed, following: followed).map { states -> [Pushed] in
                    let snapshots = Result { () throws(AutomationError) -> [Instance.Snapshot] in
                        let listed = try states.get()
                        let now: ContinuousClock.Instant = .now
                        let activeProcesses: Set<ProcessInstance> = Set(listed.keys.map(\.process))
                        portCache.withLock { cache in cache = cache.filter { process, _ in activeProcesses.contains(process) } }
                        return
                            try listed
                            .map { entry -> Result<Instance.Snapshot, AutomationError> in
                                Result { () throws(AutomationError) in
                                    let ports: Result<[in_port_t], Errno>
                                    if case .running(let activity) = entry.value.state {
                                        let launching: Bool = activity.isLaunching
                                        let cached: Result<[in_port_t], Errno>? = portCache.withLock { cache in
                                            guard let stored = cache[entry.key.process], stored.launching == launching, stored.at.duration(to: now) < Self.portCacheTTL else { return nil }
                                            return stored.ports
                                        }
                                        if let cached {
                                            ports = cached
                                        } else {
                                            let fresh = Result { () throws(Errno) -> [in_port_t] in try entry.key.process.listeningPorts() }
                                            portCache.withLock { cache in cache[entry.key.process] = PortCacheEntry(at: now, launching: launching, ports: fresh) }
                                            ports = fresh
                                        }
                                    } else {
                                        ports = .success([])
                                    }
                                    return try Instance.Snapshot(entry.key, state: entry.value.state, language: entry.value.language, listeningPorts: ports)
                                }
                            }
                            .filter { snapshot in snapshot[case: \.failure]?.reason != .absent }
                            .map { snapshot throws(AutomationError) in try snapshot.get() }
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
            case .installations(let name):
                let named = NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name)
                let matched = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, named])
                let found = await Installation.search(matched, in: []).first(where: { _ in true })
                try Task.checkCancellation()
                guard let found else { throw ApplicationsFailure(subject: name, reason: .refused) }
                return .value(ClaimedListing(found))
            case .installation(let url):
                return try .value(ClaimedInstallation(Installation(at: url, matching: predicate)))
            case .pasteboard(let content):
                return try await .value(Pasteboard(.general, reading: content))
            case .watch(let process, let mode):
                return try await observations.perform(for: process) {
                    let session = try await sessions.resolve(process, matching: matching)
                    let usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
                    let powerAssertions = Result { () throws(HostFailure) in try SystemSleep.assertions(of: process) }
                    let snapshot = try await Instance.Snapshot(session.instance, state: session.current, language: session.language, usage: usage, powerAssertions: powerAssertions)
                    try Self.requireLive(process)
                    switch mode {
                        case .passive: await session.setPassive()
                        case .active: await session.setActive()
                    }
                    try Self.requireLive(process)
                    return .value(snapshot)
                }
            case .release(let process):
                return try await observations.perform(for: process) {
                    await sessions.release(process)
                    return .value(nil)
                }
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
                return .value(QuitResult(state: result.state, released: result.released))
            case .dictionary(let url):
                return try await .value(dictionaries.dictionary(of: Installation(at: url, matching: predicate)))
            case .execute(let process, let arguments):
                let result = try await sessions.resolve(process, matching: matching).execute(arguments: arguments, dictionaries: dictionaries)
                return .value(ExecuteResult(reply: result.reply, written: EncodedResult(result.written), released: result.released))
            case .capture(let process, let source, let longestSide, .still(let annotations, let text)):
                let session = try await sessions.resolve(process, matching: matching)
                try LoginSession.require("capture")
                let captured = try await session.capture(source, longestSide: longestSide, annotations: annotations, recognizeText: text)
                return .value(CaptureResult(frames: captured.frames.map(EncodedResult.init), restored: captured.restored))
            case .capture(let process, let source, let longestSide, .recording(let keyFrameLimit, let duration, let movie)):
                let session = try await sessions.resolve(process, matching: matching)
                try LoginSession.require("recording")
                let recorded = await session.record(source, keyFrames: keyFrameLimit, longestSide: longestSide, movie: movie) {
                    (_: @escaping @Sendable (Int) -> Void) async throws(AutomationError) in
                    do { try await Task.sleep(for: duration) } catch { throw AutomationError(subject: "recording", reason: .cancelled) }
                }
                try recorded.value.get()
                return try .value(CaptureResult(frames: recorded.frames.get().map { frame in EncodedResult(Result<Recording.KeyFrame, Never>.success(frame)) }, restored: recorded.restored))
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

    private static func requireLive(_ process: ProcessInstance) throws(AutomationError) {
        switch Result(catching: { () throws(Errno) in try ProcessInstance(of: process.pid) }) {
            case .success(let current) where current == process: break
            case .success, .failure(.noSuchProcess): throw AutomationError(subject: process.rawValue, reason: .absent)
            case .failure(let error): throw AutomationError(subject: process.rawValue, reason: .system(error))
        }
    }
}
