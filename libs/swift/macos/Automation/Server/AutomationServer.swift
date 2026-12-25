internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import Hosting
public import JSONRPC
internal import Logging
internal import MemberwiseInit
internal import Processes
internal import Search
internal import ServiceLifecycle
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CLAIMS]

private struct ServerClaim: Codable, Hashable, Sendable {
    let prefixes: [String]
    let server: String
    let scope: String

    static func declared(by installation: Installation) throws(ApplicationError) -> Self? { try installation.infoPlistValue(Self.self, forKey: "AutomationServerClaim") }

    func covers(_ bundleIdentifier: String?) -> Bool { bundleIdentifier.map { identifier in prefixes.contains(where: identifier.hasPrefix) } ?? false }
}

private struct ClaimedInstallation: Encodable, Sendable {
    private enum CodingKeys: CodingKey { case claim }

    let installation: Installation
    let claim: ServerClaim?

    init(_ installation: Installation) throws(ApplicationError) { (self.installation, claim) = try (installation, ServerClaim.declared(by: installation)) }

    func encode(to encoder: any Encoder) throws(any Error) {
        try installation.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(claim, forKey: .claim)
    }
}

private struct ClaimedListing: Encodable, Sendable {
    let installations: [ClaimedInstallation]
    let unreadable: [ApplicationError]

    init(_ listing: Installation.Listing) {
        let reads = listing.installations.map { installation in Result { () throws(ApplicationError) in try ClaimedInstallation(installation) } }
        (installations, unreadable) = (reads.compactMap { read in read[case: \.success] }, listing.unreadable.map(\.failure) + reads.compactMap { read in read[case: \.failure] })
    }
}

// --- [REQUESTS]

enum AutomationRequest: Decodable, Sendable {
    struct Application: Decodable, Sendable {
        let url: URL
        let instance: ProcessInstance?
    }

    case subscribe
    case installations(name: String)
    case installation(url: URL)
    case pasteboard(content: Bool)
    case watch(instance: ProcessInstance, mode: ApplicationSession.ObservationMode)
    case release(instance: ProcessInstance)
    case interface(instance: ProcessInstance, scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers?)
    case query(instance: ProcessInstance, query: InterfaceQuery)
    case actions(instance: ProcessInstance, ref: ElementReference)
    case intern(instance: ProcessInstance, locators: [Locator])
    case installationsOpening(document: URL)
    case launch(url: URL, documents: [URL], arguments: [String], environment: [String: String], new: Bool, openParameters: [String: AppleEventValue])
    case act(instance: ProcessInstance, steps: [ActionStep], record: Recording.Options?, observe: Set<ActionPolicy.Observation>?, through: InputRoute.Kind?, batch: ActionPolicy.Batch?)
    case activate(instance: ProcessInstance)
    case quit(instance: ProcessInstance, mode: ApplicationSession.QuitMode, within: Capture.Milliseconds?)
    case dictionary(url: URL)
    case execute(instance: ProcessInstance, arguments: [String: AppleEventValue])
    case capture(instance: ProcessInstance, source: Capture.Source, longestSide: Capture.LongestSide?, mode: Capture.Mode)
    case screen(longestSide: Capture.LongestSide?)
    case scale(image: Data, longestSide: Capture.LongestSide)
    case diagnostics(application: Application?, folders: [LogLine.Folder], since: Capture.Milliseconds?, limit: UInt, find: String?)
}

extension AutomationRequest {
    private var requiresConsole: Bool {
        switch self {
        case .capture, .screen: true
        case .subscribe, .installations, .installation, .pasteboard, .watch, .release, .interface, .query, .actions, .intern, .installationsOpening, .launch, .act, .activate, .quit, .dictionary,
            .execute, .scale, .diagnostics:
            false
        }
    }

    fileprivate func perform(
        claim: ServerClaim?, sessions: SessionRegistry, watching: AsyncLock<ProcessInstance>, configuration: AutomationServer.Configuration, clock: some Clock<Duration> & Sendable = ContinuousClock()
    ) async throws(AutomationError) -> JSONRPC::Server.Response {
        try AutomationError.checkCancellation()
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: String(reflecting: Self.self))
        defer { ProcessInfo.processInfo.endActivity(activity) }
        _ = try await requiresConsole ? LoginSession.require() : nil
        let matching: @Sendable (String?) -> Bool = { identifier in claim?.covers(identifier) ?? true }
        let isClaimed: @Sendable (Installation) -> Bool = { installation in matching(installation.identifier) }
        let claimed = { (url: URL) throws(AutomationError) -> Installation in
            switch try AutomationError.catching({ try Installation(at: url) }) {
            case let installation where isClaimed(installation): installation
            default: throw .outsideClaim
            }
        }
        switch self {
        case .subscribe: return await Self.subscribe(matching: matching, sessions: sessions, listeningPortLifetime: configuration.listeningPortLifetime, clock: clock)
        case .installations(let name):
            return switch await Installation.search(named: name).first(where: { _ in true }) {
            case let found?: .value(ClaimedListing(found.filter(isClaimed)))
            case nil: throw AutomationError.refused
            }
        case .installation(let url): return try .value(AutomationError.catching { try ClaimedInstallation(claimed(url)) })
        case .pasteboard(let content): return try await .value(Pasteboard(reading: content))
        case .watch(let process, let mode):
            func snapshot() async throws(AutomationError) -> RunningApplication.Snapshot {
                let absent = AutomationError.absent
                let session = try await sessions.resolve(process, matching: matching)
                let (state, language) = await (session.state, session.language)
                let snapshot = try process.read(exited: absent) { () throws(AutomationError) in
                    let usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
                    let power = Result { () throws(HostError) in try SystemSleep.assertions(of: process) }
                    return try RunningApplication.Snapshot(session.instance, state: state, language: language, usage: usage, powerAssertions: power)
                }
                await session.watch(mode)
                return try process.read(exited: absent) { () throws(AutomationError) in snapshot }
            }
            return try await .value(watching.withLock(for: process) { () async throws(AutomationError) in try await withTaskCancellationShield(operation: snapshot) })
        case .release(let process):
            try await watching.withLock(for: process) { () async throws(AutomationError) in await withTaskCancellationShield { await sessions.release(process) } }
            return .value(nil)
        case .interface(let process, let scope, let known): return try await .value(sessions.resolve(process, matching: matching).interface(scope, known: known))
        case .query(let process, let query): return try await .value(sessions.resolve(process, matching: matching).query(query))
        case .actions(let process, let ref): return try await .value(sessions.resolve(process, matching: matching).actions(for: ref))
        case .intern(let process, let locators): return try await .value(sessions.resolve(process, matching: matching).intern(locators))
        case .installationsOpening(let document):
            let listing = try await AutomationError.catching { try await Installation.opening(document) }
            let opening = listing.filter(isClaimed)
            return switch opening.installations.isEmpty {
            case false: .value(ClaimedListing(opening))
            case true:
                throw .unmatched(
                    SearchError(subject: "application opening \(document.isFileURL ? document.path(percentEncoded: false) : document.absoluteString)", candidates: listing.installations.map(\.name)))
            }
        case .launch(let url, let documents, let arguments, let environment, let new, let openParameters):
            return try .stream(sessions.launch(claimed(url), opening: documents, with: openParameters, arguments: arguments, environment: environment, newInstance: new).map(\.self))
        case .act(let process, let steps, let record, let observe, let through, let batch):
            var policy = configuration.actionPolicy
            policy.observations = observe ?? policy.observations
            policy.through = through
            policy.batch = batch ?? policy.batch
            return try await .value(sessions.resolve(process, matching: matching).perform(steps, record: record, policy: policy, clock: clock))
        case .activate(let process): return try await .value(sessions.resolve(process, matching: matching).activate())
        case .quit(let process, let mode, let limit): return try await .value(QuitResult(sessions.resolve(process, matching: matching).quit(mode, within: limit?.duration)))
        case .dictionary(let url): return try await .value(sessions.scriptingDictionary(of: claimed(url)))
        case .execute(let process, let arguments): return try await .value(ExecuteResult(sessions.resolve(process, matching: matching).execute(arguments: arguments)))
        case .capture(let process, let source, let longestSide, .still(let annotations, let text, let names)):
            return try await .value(
                CaptureResult(
                    sessions.resolve(process, matching: matching).capture(source, longestSide: longestSide, annotations: annotations, recognizeText: text ?? false, nameControls: names ?? false)))
        case .capture(let process, let source, let longestSide, .recording(let keyFrameLimit, let duration, let movie)):
            return try await .value(
                CaptureResult(
                    sessions.resolve(process, matching: matching).record(Recording.Options(source: source, keyFrameLimit: keyFrameLimit, longestSide: longestSide, movie: movie)) {
                        (_: @escaping @Sendable (Int) -> Void) async throws(AutomationError) in try await AutomationError.catching { try await clock.sleep(for: duration.duration) }
                    }))
        case .screen(let longestSide): return try await .value(CaptureResult((frames: Capture.screen(longestSide: longestSide), activation: nil, restored: nil)))
        case .scale(let image, let longestSide): return try await .value(Scaled(Capture.scale(image, longestSide: longestSide)))
        case .diagnostics(let application, let folders, let since, let limit, let find):
            return try await .value(
                sessions.diagnostics(of: application.map { app in (app.url, app.instance) }, folders: folders, since: since?.duration, limit: Int(clamping: limit), find: find, matching: matching))
        }
    }

    private static func subscribe<Timing: Clock<Duration> & Sendable>(
        matching: @escaping @Sendable (String?) -> Bool, sessions: SessionRegistry, listeningPortLifetime: Duration, clock: Timing
    ) async -> JSONRPC::Server.Response {
        let claimed: @Sendable (NSRunningApplication) -> Bool = { application in matching(application.bundleIdentifier) }
        let listings = await Installation.search(in: .directories(FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask))).map { listing in
            listing.filter { installation in matching(installation.identifier) }
        }.removeDuplicates().map { listing in [Pushed.installations(ClaimedListing(listing))] }
        let ports: [ProcessInstance: (at: Timing.Instant, status: InstanceState.Activity.Status, read: Result<[in_port_t], Errno>)] = [:]
        let instances = sessions.states(of: claimed).reductions(into: (ports: ports, pushed: [Pushed]())) { held, states in
            let now = clock.now
            let listed = states.map { listed in
                listed.map { instance, tracked in
                    (
                        instance: instance, tracked: tracked,
                        ports: tracked.state.running.map { activity in
                            held.ports[instance.process].flatMap { cached in cached.status == activity.status && cached.at.duration(to: now) < listeningPortLifetime ? cached : nil } ?? (
                                at: now, status: activity.status, read: Result { () throws(Errno) in try instance.process.listeningPorts() }
                            )
                        }
                    )
                }
            }
            held.ports =
                listed[case: \.success].map { entries in Dictionary(entries.compactMap { entry in entry.ports.map { ports in (entry.instance.process, ports) } }) { _, latest in latest } }
                ?? held.ports
            held.pushed = [
                .instances(
                    read: EncodedResult(
                        listed.flatMap { entries in
                            Result { () throws(AutomationError) in
                                try entries.map { entry in
                                    Result { () throws(AutomationError) in
                                        try RunningApplication.Snapshot(entry.instance, state: entry.tracked.state, language: entry.tracked.language, listeningPorts: entry.ports?.read)
                                    }
                                }.filter { snapshot in snapshot[case: \.failure] != .absent }.map { snapshot throws(AutomationError) in try snapshot.get() }
                            }
                        }))
            ]
        }.map(\.pushed)
        let reports = sessions.reports(of: claimed).map { batch -> [Pushed] in batch.events.map { event in Pushed.changed(read: EncodedResult(event)) } + batch.observations.map(Pushed.observed) }
        let logins = LoginSession.changes(from: sessions).map { session in [Pushed.session(read: EncodedResult(session))] }
        return .stream(batches: merge(listings, instances, merge(reports, logins)).map { batch in batch as [any Encodable & Sendable] })
    }
}

// --- [RESPONSES]

@TaggedEncodable private enum Pushed: Sendable {
    case installations(ClaimedListing)
    case instances(read: EncodedResult<[RunningApplication.Snapshot]>)
    case changed(read: EncodedResult<InstanceEvent>)
    case observed(ApplicationSession.SessionSnapshot)
    case session(read: EncodedResult<LoginSession>)
}

private struct ExecuteResult: Encodable, Sendable {
    let reply: AppleEventValue
    let written: EncodedResult<[URL]>
    let released: AutomationError?

    init(_ executed: (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?)) {
        (reply, written, released) = (executed.reply, EncodedResult(executed.written), executed.released)
    }
}

private struct QuitResult: Encodable, Sendable {
    let state: InstanceState
    let released: AutomationError?

    init(_ quit: (state: InstanceState, released: AutomationError?)) { (state, released) = quit }
}

private struct CaptureResult<Frame: Encodable & Sendable>: Encodable, Sendable {
    let frames: [Frame]
    let restored: AutomationError?

    init(_ captured: (frames: [Result<Capture, AutomationError>], activation: ApplicationSession.ActivationState?, restored: AutomationError?)) where Frame == EncodedResult<Capture> {
        (frames, restored) = (captured.frames.map(EncodedResult.init), captured.restored)
    }

    init(_ recorded: (value: Result<Void, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?)) throws(AutomationError)
    where Frame == Recording.KeyFrame { (frames, restored) = try (recorded.value.flatMap { _ in recorded.frames }.get(), recorded.restored) }
}

private struct Scaled: Encodable, Sendable {
    let png: Data
    let width: Int
    let height: Int

    init(_ image: CGImage) throws(AutomationError) { (png, width, height) = try (Capture.png(of: image), image.width, image.height) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum AutomationServer: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Sendable {
        public static func defaultSessionPolicy() -> SessionPolicy {
            var policy = SessionPolicy()
            policy.accessibility = .allApplications
            policy.foregroundRecovery = Bundle.main.executableURL.map { executable in (executable.filePath, [recoveryArgument]) }
            return policy
        }

        public var listeningPortLifetime: Duration = .seconds(2)
        public var sessionPolicy: SessionPolicy = defaultSessionPolicy()
        public var actionPolicy: ActionPolicy = ActionPolicy()
        public var server: JSONRPC::Server.Configuration = JSONRPC::Server.Configuration()
    }

    private static let recoveryArgument = "--recover-foreground"

    @MainActor public static func main(configuration: Configuration = Configuration()) -> Never {
        switch CommandLine.arguments.contains(recoveryArgument) {
        case true:
            do throws(AutomationError) { try SessionRegistry.recoverForeground() } catch { Logger(label: String(reflecting: SessionRegistry.self)).error("foreground recovery failed", error: error) }
            exit(EXIT_SUCCESS)
        case false: ()
        }
        let serving = Result { () throws(Errno) in try FileDescriptor.standardInput.stat() }.map { stat in [FileType.fifo, .socket].contains(stat.type) } == .success(true)
        let service = ClosureService {
            let claim = try ServerClaim.declared(by: Installation(at: Bundle.main.bundleURL))
            let watching = AsyncLock(keyedBy: ProcessInstance.self)
            let logger = Logger(label: String(reflecting: AutomationRequest.self))
            let onDrop: @Sendable (JSONRPCError) -> Void = { failure in logger.debug("dropped", error: failure) }
            do throws(JSONRPCError) {
                try await SessionRegistry.withSessions(policy: configuration.sessionPolicy) { sessions throws(JSONRPCError) in
                    try await JSONRPC::Server(on: .standardStreams, configuration: configuration.server, onDrop: onDrop) { (request: AutomationRequest) in
                        try await request.perform(claim: claim, sessions: sessions, watching: watching, configuration: configuration)
                    }.run()
                }
            } catch {
                switch error {
                case .cancelled: logger.info("canceled")
                default: throw error
                }
            }
        }
        var app = AppLifecycle(scopes: [AutomationRequest.self]) { serving ? [service] : [] }
        app.loginItems = { declared in serving ? [] : declared }
        app.disclaimsResponsibility = serving
        app.main()
    }
}
