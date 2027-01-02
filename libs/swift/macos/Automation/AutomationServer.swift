internal import Algorithms
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Desktop
internal import Encoding
public import Foundation
internal import Host
internal import Hosting
public import JSONRPC
internal import Logging
internal import MemberwiseInit
internal import Processes
internal import Search
internal import ServiceLifecycle
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CLAIMS]

private struct ServerClaim: Codable, Sendable {
    let prefixes: [String]
    let server: String
    let scope: String

    static func declared(by installation: Installation, under key: String) throws(ApplicationError) -> Self? { try installation.infoPlistValue(Self.self, forKey: key) }

    func covers(_ bundleIdentifier: String?) -> Bool { bundleIdentifier.map { identifier in prefixes.contains(where: identifier.hasPrefix) } ?? false }
}

struct ClaimedInstallation: Encodable, Sendable {
    private enum CodingKeys: CodingKey { case claim }

    static let readMetadata: @Sendable (Installation, Bool) async throws(ApplicationError) -> Installation.Metadata = { installation, includesAppIntents async throws(ApplicationError) in
        try await installation.metadata(includingAppIntents: includesAppIntents)
    }

    let metadata: Installation.Metadata
    private let claim: ServerClaim?
    private let refresh: UInt64?

    init(
        _ installation: Installation, includingAppIntents: Bool = false, claimedUnder key: String = AutomationServer.Configuration().claimKey, refresh: UInt64? = nil,
        read: @Sendable (Installation, Bool) async throws(ApplicationError) -> Installation.Metadata = Self.readMetadata
    ) async throws(ApplicationError) {
        claim = try ServerClaim.declared(by: installation, under: key)
        self.refresh = refresh
        metadata = try await read(installation, includingAppIntents)
    }

    private var isComplete: Bool { metadata.scriptable.failure == nil && metadata.quarantine.failure == nil }

    func encode(to encoder: any Encoder) throws(any Error) {
        try metadata.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(claim, forKey: .claim)
    }

    static func summaries(
        _ listing: Installation.Listing, defaultURL: URL? = nil, claimedUnder key: String = AutomationServer.Configuration().claimKey, reusing previous: [URL: Self] = [:],
        read: @escaping @Sendable (Installation, Bool) async throws(ApplicationError) -> Installation.Metadata = Self.readMetadata
    ) async throws(ApplicationError) -> ClaimedListing {
        let refreshes = listing.refreshes
        let reads: [Result<Self, ApplicationError>] = await listing.installations.concurrentMap(
            reusing: { installation in
                previous[installation.url].flatMap { row in row.isComplete && row.refresh == refreshes[installation.url] && row.metadata.installation == installation ? .success(row) : nil }
            }, { installation in await Result { () async throws(ApplicationError) in try await Self(installation, claimedUnder: key, refresh: refreshes[installation.url], read: read) } })
        try ApplicationError.checkCancellation()
        let installations = reads.compactMap(\.success)
        let preferred = defaultURL.flatMap { url in installations.contains { $0.metadata.installation.url == url } ? url : nil }
        let reusable = installations.lazy.filter(\.isComplete).keyed(by: \.metadata.installation.url) { _, first, _ in first }
        let failures = listing.unreadable.map(\.failure) + reads.compactMap(\.failure)
        return ClaimedListing(installations: installations, unreadable: failures, preferred: preferred, reusable: reusable)
    }
}

struct ClaimedListing: Encodable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case installations, unreadable
        case preferred = "default"
    }

    let installations: [ClaimedInstallation]
    let unreadable: [ApplicationError]
    let preferred: URL?
    let reusable: [URL: ClaimedInstallation]
}

// --- [REQUESTS]

enum AutomationRequest: Decodable, Sendable {
    struct Application: Decodable, Sendable {
        let url: URL
        let instance: ProcessInstance?
    }

    struct LaunchPresentation: Decodable, Sendable {
        let hides: Bool?
        let hidesOthers: Bool?
        let isForPrinting: Bool?
        let promptsUserIfNeeded: Bool?
        let addsToRecentItems: Bool?
        let requiresUniversalLinks: Bool?
        let restoresState: Bool?
    }

    @TaggedDecodable enum CaptureMode: Sendable {
        case still(annotations: [Capture.Annotation], text: Bool?, names: Bool?, annotationStyle: Capture.AnnotationStyle?, labelPolicy: GeneratedLabel.Policy?)
        case recording(keyFrameLimit: PositiveInteger, duration: Milliseconds, movie: URL?, showsCursor: Bool?, showMouseClicks: Bool?, maxFrameRate: Double?)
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
        within: Milliseconds?, presentation: LaunchPresentation?)

    case act(instance: ProcessInstance, steps: [ActionStep], record: Recording.Options?, observe: Set<ActionPolicy.Observation>?, through: InputRoute.Kind?, batch: ActionPolicy.Batch?)
    case activate(instance: ProcessInstance)
    case quit(instance: ProcessInstance, mode: ApplicationSession.QuitMode, within: Milliseconds?)
    case dictionary(url: URL, instance: ProcessInstance?, prompting: Bool?, within: Milliseconds?)
    case execute(instance: ProcessInstance, command: String?, arguments: [String: AppleEventValue], within: Milliseconds?)
    case capture(instance: ProcessInstance, source: Capture.Source, longestSide: PositiveInteger?, mode: CaptureMode)
    case screen(longestSide: PositiveInteger?)
    case scale(image: Data, longestSide: PositiveInteger)
    case diagnostics(application: Application?, folders: [FileLogLine.Folder], since: Milliseconds?, limit: UInt, find: String?)
}

extension AutomationRequest {
    fileprivate func perform(
        claim: ServerClaim?, sessions: SessionRegistry, watching: AsyncLock<ProcessInstance>, configuration: AutomationServer.Configuration, clock: some Clock<Duration> & Sendable = ContinuousClock()
    ) async throws(AutomationError) -> JSONRPC::Server.Response {
        let matching: @Sendable (String?) -> Bool = { identifier in claim?.covers(identifier) ?? true }
        let isClaimed: @Sendable (Installation) -> Bool = { installation in matching(installation.identifier) }
        let claimed = { (url: URL) async throws(AutomationError) -> Installation in
            let installation = try await AutomationError.catching { try await Installation.read(at: url) }
            try AutomationError.require(isClaimed(installation), .outsideClaim)
            return installation
        }
        func respond(
            _ process: ProcessInstance, retaining: Bool = false, _ value: (ApplicationSession) async throws(AutomationError) -> any Encodable & Sendable
        ) async throws(AutomationError) -> JSONRPC::Server.Response { try await .value(sessions.withSession(for: process, matching: matching, retaining: retaining, value)) }
        switch self {
        case .subscribe: return await Self.subscribe(matching: matching, sessions: sessions, configuration: configuration, clock: clock)
        case .installations(let name):
            return try await .value(AutomationError.catching { try await ClaimedInstallation.summaries(Installation.listing(named: name).filter(isClaimed), claimedUnder: configuration.claimKey) })
        case .installation(let url): return try await .value(AutomationError.catching { try await ClaimedInstallation(claimed(url), includingAppIntents: true, claimedUnder: configuration.claimKey) })
        case .pasteboard(let content): return try await .value(Pasteboard(reading: content, policy: configuration.sessionPolicy.pasteboard))
        case .watch(let process, let mode):
            func snapshot() async throws(AutomationError) -> RunningApplication.Snapshot {
                let instance = try sessions.instance(process, matching: matching)
                let bundle = try AutomationError.require(instance.installedBundle, or: .absent)
                let session = try await sessions.session(for: instance)
                await session.watch(mode)
                let usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
                let power = Result { () throws(HostError) in try SystemSleep.assertions(of: process) }
                let ports = Result { () throws(Errno) in try process.listeningPorts() }
                func current(_ session: isolated ApplicationSession) throws(AutomationError) -> RunningApplication.Snapshot {
                    try session.requireOpen()
                    return RunningApplication.Snapshot(
                        instance, bundle: bundle, state: session.state, language: session.language, referenceScope: session.referenceScope, usage: usage, powerAssertions: power, listeningPorts: ports)
                }
                return try await current(session)
            }
            return try await .value(watching.withLock(for: process) { () async throws(AutomationError) in try await withTaskCancellationShield(operation: snapshot) })
        case .release(let process):
            try await watching.withLock(for: process) { () async throws(AutomationError) in await withTaskCancellationShield { await sessions.release(process) } }
            return .value(nil)
        case .interface(let process, let scope, let known):
            return try await respond(process, retaining: true) { session async throws(AutomationError) in try await session.interface(scope, known: known) }
        case .query(let process, let query): return try await respond(process, retaining: true) { session async throws(AutomationError) in try await session.query(query) }
        case .intern(let process, let locators): return try await respond(process, retaining: true) { session in await session.intern(locators) }
        case .installationsOpening(let document):
            let openers = try await AutomationError.catching { try await Installation.opening(.url(document)) }
            let opening = try await AutomationError.catching {
                try await ClaimedInstallation.summaries(openers.listing.filter(isClaimed), defaultURL: openers.defaultURL, claimedUnder: configuration.claimKey)
            }
            try AutomationError.require(
                !opening.installations.isEmpty, .unmatched(SearchError(subject: "application opening \(document.absoluteString)", candidates: openers.listing.installations.map(\.name))))
            return .value(opening)
        case .launch(let url, let documents, let arguments, let environment, let new, let openParameters, let instance, let activate, let within, let presentation):
            return try await .stream(
                sessions.launch(
                    claimed(url), instance: instance, within: within?.duration, opening: documents, with: openParameters,
                    options: LaunchOptions(
                        arguments: arguments, environment: environment, createsNewInstance: new, activates: activate ?? false, hides: presentation?.hides ?? false,
                        hidesOthers: presentation?.hidesOthers ?? false, isForPrinting: presentation?.isForPrinting ?? false, promptsUserIfNeeded: presentation?.promptsUserIfNeeded ?? false,
                        addsToRecentItems: presentation?.addsToRecentItems ?? false, requiresUniversalLinks: presentation?.requiresUniversalLinks ?? false,
                        stateRestoration: presentation?.restoresState == true ? .restore : .discard)))
        case .act(let process, let steps, let record, let observe, let through, let batch):
            var policy = configuration.actionPolicy
            (policy.observations, policy.through, policy.batch) = (observe ?? policy.observations, through ?? policy.through, batch ?? policy.batch)
            return try await respond(process, retaining: true) { session async throws(AutomationError) in try await session.perform(steps, record: record, policy: policy, clock: clock) }
        case .activate(let process): return try await respond(process) { session async throws(AutomationError) in try await session.activate() }
        case .quit(let process, let mode, let limit): return try await respond(process) { session async throws(AutomationError) in try await QuitResult(session.quit(mode, within: limit?.duration)) }
        case .dictionary(let url, let instance, let prompting, let within):
            return try await .value(sessions.scriptingDictionary(of: claimed(url), instance: instance, prompting: prompting ?? false, within: within?.duration))
        case .execute(let process, let command, let arguments, let within):
            let query = try command.map { code throws(AutomationError) in try AutomationError.require(ScriptingDictionary.Command.Query(eventCode: code), or: .event(.invalidData)) }
            return try await respond(process) { session async throws(AutomationError) in try await ExecuteResult(session.execute(query ?? .script, arguments: arguments, within: within?.duration)) }
        case .capture(let process, let source, let longestSide, let mode):
            return try await respond(process) { session async throws(AutomationError) -> any Encodable & Sendable in
                switch mode {
                case .still(let annotations, let text, let names, let annotationStyle, let labelPolicy):
                    return try await CaptureResult(
                        session.capture(
                            source, options: CaptureOptions(longestSide: longestSide?.rawValue), annotations: annotations, annotationStyle: annotationStyle ?? .standard, recognizeText: text ?? false,
                            nameControls: names ?? false, labelPolicy: labelPolicy ?? .standard))
                case .recording(let keyFrameLimit, let duration, let movie, let showsCursor, let showMouseClicks, let maxFrameRate):
                    let options = Recording.Options(
                        source: source, keyFrameLimit: keyFrameLimit, longestSide: longestSide, movie: movie, showsCursor: showsCursor, showMouseClicks: showMouseClicks, maxFrameRate: maxFrameRate)
                    return try await CaptureResult(
                        session.record(options) { (_: @escaping @Sendable (Int) -> Void) async throws(AutomationError) in
                            try await AutomationError.catching { try await clock.sleep(for: duration.duration) }
                        })
                }
            }
        case .screen(let longestSide):
            return try await .value(CaptureResult((frames: Capture.screen(CaptureOptions(longestSide: longestSide?.rawValue, ignoresShadows: false)), activation: nil, restored: nil)))
        case .scale(let image, let longestSide): return try await .value(Capture.Image(Capture.scale(image, longestSide: longestSide)))
        case .diagnostics(let application, let folders, let since, let limit, let find):
            return try await .value(
                sessions.diagnostics(of: application.map { app in (app.url, app.instance) }, folders: folders, since: since?.duration, limit: Int(clamping: limit), find: find, matching: matching))
        }
    }

    private static func subscribe<Timing: Clock<Duration> & Sendable>(
        matching: @escaping @Sendable (String?) -> Bool, sessions: SessionRegistry, configuration: AutomationServer.Configuration, clock: Timing
    ) async -> JSONRPC::Server.Response {
        let claimed: @Sendable (NSRunningApplication) -> Bool = { application in matching(application.bundleIdentifier) }
        let found = await Installation.search(in: .directories(configuration.applicationDirectories), configuration: .init(includesRepeatedListings: true))
        let listings = found.reductions((complete: Installation.Listing?.none, reusable: [URL: ClaimedInstallation](), event: ServerEvent?.none)) { previous, catalog in
            let listing = catalog.filter { installation in matching(installation.identifier) }
            do throws(ApplicationError) {
                let update = previous.complete == listing ? nil : try await ClaimedInstallation.summaries(listing, claimedUnder: configuration.claimKey, reusing: previous.reusable)
                let reusable = update?.reusable ?? previous.reusable
                return (reusable.count == listing.installations.count ? listing : nil, reusable, update.map(ServerEvent.installations))
            } catch .cancelled { return (nil, previous.reusable, nil) } catch {
                Logger(label: String(reflecting: ClaimedInstallation.self)).error("installation inventory failed", error: error)
                return (nil, previous.reusable, nil)
            }
        }.compactMap { state in state.event.map { [$0] } }
        let ports: [ProcessInstance: (at: Timing.Instant, status: InstanceState.Activity.Status, read: Result<[in_port_t], Errno>)] = [:]
        let subscription = sessions.subscribe(to: claimed)
        let instances = subscription.states.reductions((ports: ports, pushed: [ServerEvent]())) { previous, states in
            let now = clock.now
            let current =
                states.success.map { entries in
                    Dictionary(
                        entries.compactMap { instance, tracked in
                            tracked.state.running.map { activity in
                                let process = instance.process
                                let cached = previous.ports[process].flatMap { sample in
                                    sample.status == activity.status && sample.at.duration(to: now) < configuration.listeningPortLifetime ? sample : nil
                                }
                                let sample = cached ?? (at: now, status: activity.status, read: Result { () throws(Errno) in try process.listeningPorts() })
                                return (process, sample)
                            }
                        }
                    ) { _, latest in latest }
                } ?? previous.ports
            let snapshots = states.map { entries in
                entries.compactMap { instance, tracked in
                    instance.installedBundle.map { bundle in
                        RunningApplication.Snapshot(
                            instance, bundle: bundle, state: tracked.state, language: tracked.language, referenceScope: tracked.referenceScope, listeningPorts: current[instance.process]?.read)
                    }
                }
            }
            return (ports: current, pushed: [ServerEvent.instances(read: EncodedResult(snapshots))])
        }.map(\.pushed)
        let reports = subscription.reports.map(\.notifications)
        let logins = LoginSession.changes(from: sessions).map { session in [ServerEvent.session(read: EncodedResult(session))] }
        let inventory = merge(listings, instances, logins).map { batch in batch as [any Encodable & Sendable] }
        return .stream(batches: merge(inventory, reports))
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
        let referenceScope: UUID?
        let launchDate: Date?
        let usage: EncodedResult<ResourceUsage>?
        let powerAssertions: EncodedResult<[SystemSleep.Assertion.Kind: [String]]>?
        let state: InstanceState
        let listeningPorts: EncodedResult<[in_port_t]>

        init(
            _ instance: RunningApplication, bundle: (url: URL, identifier: String), state: InstanceState, language: Locale.Language?, referenceScope: UUID?, usage: Result<ResourceUsage, Errno>? = nil,
            powerAssertions: Result<[SystemSleep.Assertion.Kind: [String]], HostError>? = nil, listeningPorts: Result<[in_port_t], Errno>?
        ) {
            (url, identifier) = bundle
            self.instance = instance.process
            name = instance.localizedName
            self.language = language?.minimalIdentifier
            self.referenceScope = referenceScope
            launchDate = instance.launchDate
            self.usage = usage.map(EncodedResult.init)
            self.powerAssertions = powerAssertions.map(EncodedResult.init)
            self.state = state
            self.listeningPorts = EncodedResult(state.running.flatMap { _ in listeningPorts } ?? .success([]))
        }
    }
}

@TaggedEncodable private enum ServerEvent: Sendable {
    case installations(ClaimedListing)
    case instances(read: EncodedResult<[RunningApplication.Snapshot]>)
    case changed(referenceScope: UUID, read: EncodedResult<InstanceEvent>)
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

struct CaptureResult<Frame: Encodable & Sendable>: Encodable, Sendable {
    let frames: [Frame]
    let activation: ApplicationSession.ActivationState?
    let restored: AutomationError?

    init(_ captured: (frames: [Result<Capture, AutomationError>], activation: ApplicationSession.ActivationState?, restored: AutomationError?)) where Frame == EncodedResult<Capture> {
        (frames, activation, restored) = (captured.frames.map(EncodedResult.init), captured.activation, captured.restored)
    }

    init(_ recorded: (value: Result<Void, AutomationError>, frames: Result<[Recording.KeyFrame], AutomationError>, restored: AutomationError?)) throws(AutomationError)
    where Frame == Recording.KeyFrame {
        let shown = recorded.value.flatMap { _ in recorded.frames }.mapError { failure in failure.adding([recorded.restored]) }
        (frames, activation, restored) = try (shown.get(), nil, recorded.restored)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication { fileprivate var installedBundle: (url: URL, identifier: String)? { bundleURL.flatMap { url in self.bundleIdentifier.map { (url, $0) } } } }

extension SessionRegistry.Reports {
    var notifications: [any Encodable & Sendable] {
        let changes = events.map { event in ServerEvent.changed(referenceScope: event.referenceScope, read: EncodedResult(event.read)) }
        return changes + observations.sorted { first, second in first.key < second.key }.map { _, observation in ServerEvent.observed(observation.snapshot) }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public enum AutomationServer: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Sendable {
        public var listeningPortLifetime: Duration = .seconds(2)
        public var applicationDirectories: [URL] = FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask)
        public var claimKey: String = "AutomationServerClaim"
        public var recoveryArgument: String = "--recover-foreground"
        public var sessionPolicy: SessionPolicy = SessionPolicy(accessibility: .allApplications)
        public var actionPolicy: ActionPolicy = ActionPolicy()
        public var server: JSONRPC::Server.Configuration = JSONRPC::Server.Configuration()

        fileprivate var recoverablePolicy: SessionPolicy {
            let executable = Bundle.main.executableURL.flatMap { executable in FilePath(executable) }
            var policy = sessionPolicy
            policy.foregroundRecovery = policy.foregroundRecovery ?? executable.map { executable in (executable, [recoveryArgument]) }
            return policy
        }
    }

    @MainActor public static func main(configuration: Configuration = Configuration()) -> Never { CommandLine.arguments.contains(configuration.recoveryArgument) ? recover() : serve(configuration) }

    private static func recover() -> Never {
        switch Result(catching: SessionRegistry.recoverForeground) {
        case .success: exit(EXIT_SUCCESS)
        case .failure(let error):
            Logger(label: String(reflecting: SessionRegistry.self)).error("foreground recovery failed", error: error)
            exit(EXIT_FAILURE)
        }
    }

    @MainActor private static func serve(_ configuration: Configuration) -> Never {
        let serving = Result { () throws(Errno) in try FileDescriptor.standardInput.stat() }.map { stat in [FileType.fifo, .socket].contains(stat.type) } == .success(true)
        let service = ClosureService {
            let claim = try await ServerClaim.declared(by: Installation.read(at: Bundle.main.bundleURL), under: configuration.claimKey)
            let watching = AsyncLock(keyedBy: ProcessInstance.self)
            let label = String(reflecting: AutomationRequest.self)
            let logger = Logger(label: label)
            let onDrop: @Sendable (JSONRPCError) -> Void = { failure in logger.debug("dropped", error: failure) }
            try await SessionRegistry.withSessions(policy: configuration.recoverablePolicy) { sessions throws(JSONRPCError) in
                try await JSONRPC::Server(on: .standardStreams, configuration: configuration.server, onDrop: onDrop) { (request: AutomationRequest) async throws(AutomationError) in
                    try AutomationError.checkCancellation()
                    return try await ProcessInfo.processInfo.withActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: label) { () async throws(AutomationError) in
                        try await request.perform(claim: claim, sessions: sessions, watching: watching, configuration: configuration)
                    }
                }.run()
            }
        }
        var app = AppLifecycle(scopes: [AutomationRequest.self]) { serving ? [service] : [] }
        app.loginItems = serving ? nil : { @MainActor @Sendable services in services }
        app.prepareProcess = serving ? { @MainActor @Sendable () throws(any Error) in try ProcessInstance.disclaimResponsibility() } : nil
        app.main()
    }
}
