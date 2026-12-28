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

    private let includingAppIntents: Bool

    init(_ installation: Installation, includingAppIntents: Bool = false) throws(ApplicationError) {
        (self.installation, claim) = try (installation, ServerClaim.declared(by: installation))
        self.includingAppIntents = includingAppIntents
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        try installation.encode(to: encoder, includingAppIntents: includingAppIntents)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(claim, forKey: .claim)
    }
}

private struct ClaimedListing: Encodable, Sendable {
    let installations: [ClaimedInstallation]
    let unreadable: [ApplicationError]
    let `default`: URL?

    init(_ listing: Installation.Listing, defaultURL: URL? = nil) {
        let reads = listing.installations.map { installation in Result { () throws(ApplicationError) in try ClaimedInstallation(installation) } }
        (installations, unreadable) = (reads.compactMap { read in read[case: \.success] }, listing.unreadable.map(\.failure) + reads.compactMap { read in read[case: \.failure] })
        self.default = installations.first { $0.installation.url == defaultURL }?.installation.url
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
    case intern(instance: ProcessInstance, locators: [Locator])
    case installationsOpening(document: URL)
    case launch(
        url: URL, documents: [URL], arguments: [String], environment: [String: String], new: Bool, openParameters: [String: AppleEventValue], instance: ProcessInstance?, activate: Bool?,
        within: Capture.Milliseconds?)
    case act(instance: ProcessInstance, steps: [ActionStep], record: Recording.Options?, observe: Set<ActionPolicy.Observation>?, through: InputRoute.Kind?, batch: ActionPolicy.Batch?)
    case activate(instance: ProcessInstance)
    case quit(instance: ProcessInstance, mode: ApplicationSession.QuitMode, within: Capture.Milliseconds?)
    case dictionary(url: URL, instance: ProcessInstance?, prompting: Bool?, within: Capture.Milliseconds?)
    case execute(instance: ProcessInstance, command: String?, arguments: [String: AppleEventValue], within: Capture.Milliseconds?)
    case capture(instance: ProcessInstance, source: Capture.Source, longestSide: Capture.LongestSide?, mode: Capture.Mode)
    case screen(longestSide: Capture.LongestSide?)
    case scale(image: Data, longestSide: Capture.LongestSide)
    case diagnostics(application: Application?, folders: [LogLine.Folder], since: Capture.Milliseconds?, limit: UInt, find: String?)
}

extension AutomationRequest {
    fileprivate func perform(
        claim: ServerClaim?, sessions: SessionRegistry, watching: AsyncLock<ProcessInstance>, configuration: AutomationServer.Configuration, clock: some Clock<Duration> & Sendable = ContinuousClock()
    ) async throws(AutomationError) -> JSONRPC::Server.Response {
        try AutomationError.checkCancellation()
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: String(reflecting: Self.self))
        defer { ProcessInfo.processInfo.endActivity(activity) }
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
        case .installation(let url): return try .value(AutomationError.catching { try ClaimedInstallation(claimed(url), includingAppIntents: true) })
        case .pasteboard(let content): return try await .value(Pasteboard(reading: content))
        case .watch(let process, let mode):
            func snapshot() async throws(AutomationError) -> RunningApplication.Snapshot {
                let instance = try sessions.instance(process, matching: matching)
                let bundle =
                    switch instance.installedBundle {
                    case let bundle?: bundle
                    case nil: throw AutomationError.absent
                    }
                let session = try await sessions.session(for: instance)
                await session.watch(mode)
                let usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
                let power = Result { () throws(HostError) in try SystemSleep.assertions(of: process) }
                let ports = Result { () throws(Errno) in try process.listeningPorts() }
                func current(_ session: isolated ApplicationSession) throws(AutomationError) -> RunningApplication.Snapshot {
                    try session.requireOpen()
                    return RunningApplication.Snapshot(instance, bundle: bundle, state: session.state, language: session.language, usage: usage, powerAssertions: power, listeningPorts: ports)
                }
                return try await current(session)
            }
            return try await .value(watching.withLock(for: process) { () async throws(AutomationError) in try await withTaskCancellationShield(operation: snapshot) })
        case .release(let process):
            try await watching.withLock(for: process) { () async throws(AutomationError) in await withTaskCancellationShield { await sessions.release(process) } }
            return .value(nil)
        case .interface(let process, let scope, let known):
            return try await sessions.withSession(for: process, matching: matching, retaining: true) { session async throws(AutomationError) in try await .value(session.interface(scope, known: known))
            }
        case .query(let process, let query):
            return try await sessions.withSession(for: process, matching: matching, retaining: true) { session async throws(AutomationError) in try await .value(session.query(query)) }
        case .intern(let process, let locators):
            return try await sessions.withSession(for: process, matching: matching, retaining: true) { session async throws(AutomationError) in await .value(session.intern(locators)) }
        case .installationsOpening(let document):
            let openers = try await AutomationError.catching { try await Installation.opening(document) }
            let opening = ClaimedListing(openers.listing.filter(isClaimed), defaultURL: openers.defaultURL)
            return switch opening.installations.isEmpty {
            case false: .value(opening)
            case true: throw .unmatched(SearchError(subject: "application opening \(document.absoluteString)", candidates: openers.listing.installations.map(\.name)))
            }
        case .launch(let url, let documents, let arguments, let environment, let new, let openParameters, let instance, let activate, let within):
            return try .stream(
                sessions.launch(
                    claimed(url), instance: instance, within: within?.duration, opening: documents, with: openParameters, arguments: arguments, environment: environment, newInstance: new,
                    activate: activate))
        case .act(let process, let steps, let record, let observe, let through, let batch):
            var policy = configuration.actionPolicy
            (policy.observations, policy.through, policy.batch) = (observe ?? policy.observations, through ?? policy.through, batch ?? policy.batch)
            return try await sessions.withSession(for: process, matching: matching, retaining: true) { session async throws(AutomationError) in
                try await .value(session.perform(steps, record: record, policy: policy, clock: clock))
            }
        case .activate(let process): return try await sessions.withSession(for: process, matching: matching) { session async throws(AutomationError) in try await .value(session.activate()) }
        case .quit(let process, let mode, let limit):
            return try await sessions.withSession(for: process, matching: matching) { session async throws(AutomationError) in try await .value(QuitResult(session.quit(mode, within: limit?.duration)))
            }
        case .dictionary(let url, let instance, let prompting, let within):
            return try await .value(sessions.scriptingDictionary(of: claimed(url), instance: instance, prompting: prompting ?? false, within: within?.duration))
        case .execute(let process, let command, let arguments, let within):
            return try await sessions.withSession(for: process, matching: matching) { session async throws(AutomationError) in
                try await .value(ExecuteResult(session.execute(command: command, arguments: arguments, within: within?.duration)))
            }
        case .capture(let process, let source, let longestSide, let mode):
            return try await sessions.withSession(for: process, matching: matching) { session async throws(AutomationError) -> JSONRPC::Server.Response in
                switch mode {
                case .still(let annotations, let text, let names):
                    try await .value(CaptureResult(session.capture(source, longestSide: longestSide, annotations: annotations, recognizeText: text ?? false, nameControls: names ?? false)))
                case .recording(let keyFrameLimit, let duration, let movie):
                    try await .value(
                        CaptureResult(
                            session.record(.init(source: source, keyFrameLimit: keyFrameLimit, longestSide: longestSide, movie: movie)) {
                                (_: @escaping @Sendable (Int) -> Void) async throws(AutomationError) in try await AutomationError.catching { try await clock.sleep(for: duration.duration) }
                            }))
                }
            }
        case .screen(let longestSide): return try await .value(CaptureResult((frames: Capture.screen(longestSide: longestSide), activation: nil, restored: nil)))
        case .scale(let image, let longestSide): return try await .value(ScaledImage(Capture.scale(image, longestSide: longestSide)))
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
        }.removeDuplicates().map { listing in [ServerEvent.installations(ClaimedListing(listing))] }
        let ports: [ProcessInstance: (at: Timing.Instant, status: InstanceState.Activity.Status, read: Result<[in_port_t], Errno>)] = [:]
        let instances = sessions.states(of: claimed).reductions((ports: ports, pushed: [ServerEvent]())) { previous, states in
            let now = clock.now
            let current =
                states[case: \.success].map { entries in
                    Dictionary(
                        entries.compactMap { instance, tracked in
                            tracked.state.running.map { activity in
                                let process = instance.process
                                let sample =
                                    switch previous.ports[process] {
                                    case let cached? where cached.status == activity.status && cached.at.duration(to: now) < listeningPortLifetime: cached
                                    default: (at: now, status: activity.status, read: Result { () throws(Errno) in try process.listeningPorts() })
                                    }
                                return (process, sample)
                            }
                        }
                    ) { _, latest in latest }
                } ?? previous.ports
            let snapshots = states.map { entries in
                entries.compactMap { instance, tracked in
                    instance.installedBundle.map { bundle in
                        RunningApplication.Snapshot(instance, bundle: bundle, state: tracked.state, language: tracked.language, listeningPorts: current[instance.process]?.read)
                    }
                }
            }
            return (ports: current, pushed: [ServerEvent.instances(read: EncodedResult(snapshots))])
        }.map(\.pushed)
        let reports = sessions.reports(of: claimed).map { batch -> [ServerEvent] in
            batch.events.map { event in ServerEvent.changed(read: EncodedResult(event)) } + batch.observations.map(ServerEvent.observed)
        }
        let logins = LoginSession.changes(from: sessions).map { session in [ServerEvent.session(read: EncodedResult(session))] }
        return .stream(batches: merge(listings, instances, merge(reports, logins)).map { batch in batch as [any Encodable & Sendable] })
    }
}

// --- [RESPONSES]

extension RunningApplication {
    fileprivate struct Snapshot: Encodable, Sendable {
        let instance: ProcessInstance
        let identifier: String
        let name: String?
        let url: URL
        let language: String?
        let launchDate: Date?
        let usage: EncodedResult<ResourceUsage>?
        let powerAssertions: EncodedResult<[SystemSleep.Assertion.Kind: [String]]>?
        let state: InstanceState
        let listeningPorts: EncodedResult<[in_port_t]>

        init(
            _ instance: RunningApplication, bundle: (url: URL, identifier: String), state: InstanceState, language: Locale.Language?, usage: Result<ResourceUsage, Errno>? = nil,
            powerAssertions: Result<[SystemSleep.Assertion.Kind: [String]], HostError>? = nil, listeningPorts: Result<[in_port_t], Errno>?
        ) {
            (url, identifier) = bundle
            self.instance = instance.process
            name = instance.localizedName
            self.language = language?.minimalIdentifier
            launchDate = instance.launchDate
            self.usage = usage.map(EncodedResult.init)
            self.powerAssertions = powerAssertions.map(EncodedResult.init)
            self.state = state
            self.listeningPorts = EncodedResult(state.running.flatMap { _ in listeningPorts } ?? .success([]))
        }
    }

    fileprivate var installedBundle: (url: URL, identifier: String)? { bundleURL.flatMap { url in self.bundleIdentifier.map { (url, $0) } } }
}

@TaggedEncodable private enum ServerEvent: Sendable {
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

private struct ScaledImage: Encodable, Sendable {
    let png: Data
    let width: Int
    let height: Int

    init(_ image: CGImage) throws(AutomationError) { (png, width, height) = try (Capture.png(of: image), image.width, image.height) }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
            do throws(AutomationError) {
                try SessionRegistry.recoverForeground()
                exit(EXIT_SUCCESS)
            } catch {
                Logger(label: String(reflecting: SessionRegistry.self)).error("foreground recovery failed", error: error)
                exit(EXIT_FAILURE)
            }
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
            } catch .cancelled { return }
        }
        var app = AppLifecycle(scopes: [AutomationRequest.self]) { serving ? [service] : [] }
        app.loginItems = serving ? nil : { @MainActor @Sendable services in services }
        app.disclaimsResponsibility = serving
        app.main()
    }
}
