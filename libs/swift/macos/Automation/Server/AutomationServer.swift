internal import AppKit
internal import AppleEvents
package import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Diagnostics
internal import Dispatch
internal import Encoding
internal import Errors
package import Foundation
internal import Host
internal import Logging
internal import OrderedCollections
internal import Processes
internal import RPC
internal import ServiceLifecycle
internal import ServiceManagement
internal import System
internal import Telemetry
internal import Tracing
internal import Trust
internal import UnixSignals

// --- [MODELS] --------------------------------------------------------------------------

struct ServerClaim: Codable, Hashable, Sendable {
    let prefixes: [String]
    let server: String
    let scope: String

    var predicate: NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: prefixes.map { prefix in NSPredicate(format: "%K BEGINSWITH %@", NSMetadataItemCFBundleIdentifierKey, prefix) }) }

    static func declared(by installation: Installation) throws(DomainError<ApplicationReason>) -> Self? { try installation.infoPlistValue(Self.self, forKey: "AutomationServerClaim") }

    func matches(_ application: NSRunningApplication) -> Bool { application.bundleIdentifier.map { identifier in prefixes.contains(where: identifier.hasPrefix) } ?? false }
}

private struct ClaimedInstallation: Encodable, Sendable {
    private enum CodingKeys: CodingKey { case claim }

    let installation: Installation
    let claim: ServerClaim?

    init(_ installation: Installation) throws(DomainError<ApplicationReason>) { (self.installation, claim) = try (installation, ServerClaim.declared(by: installation)) }

    func encode(to encoder: any Encoder) throws {
        try installation.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(claim, forKey: .claim)
    }
}

private struct ClaimedListing: Encodable, Sendable {
    let installations: [ClaimedInstallation]
    let unreadable: [DomainError<ApplicationReason>]

    init(_ listing: Installation.Listing) {
        let reads = listing.installations.map { installation in Result { () throws(DomainError<ApplicationReason>) in try ClaimedInstallation(installation) } }
        (installations, unreadable) = (reads.compactMap { read in read[case: \.success] }, listing.unreadable + reads.compactMap { read in read[case: \.failure] })
    }
}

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
    case diagnostics(application: Application?, folders: [LogLine.Folder], since: Capture.Milliseconds?, limit: UInt, find: String?)
}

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
    let released: DomainError<AutomationReason>?

    init(_ executed: (reply: AppleEventValue, written: Result<[URL], DomainError<AutomationReason>>, released: DomainError<AutomationReason>?)) {
        (reply, written, released) = (executed.reply, EncodedResult(executed.written), executed.released)
    }
}

private struct QuitResult: Encodable, Sendable {
    let state: InstanceState
    let released: DomainError<AutomationReason>?

    init(_ quit: (state: InstanceState, released: DomainError<AutomationReason>?)) { (state, released) = quit }
}

private struct CaptureResult<Frame: Encodable & Sendable>: Encodable, Sendable {
    let frames: [Frame]
    let restored: DomainError<AutomationReason>?
}

private struct Scaled: Encodable, Sendable {
    let png: Data
    let width: Int
    let height: Int

    init(_ image: CGImage) throws(DomainError<AutomationReason>) { (png, width, height) = try (Capture.png(of: image), image.width, image.height) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class Termination: NSObject, NSApplicationDelegate {
    nonisolated let quits = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var asking: NSApplication?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        asking = sender
        quits.continuation.yield()
        return .terminateLater
    }

    func end(_ status: Int32) -> Never {
        asking?.reply(toApplicationShouldTerminate: status == EXIT_SUCCESS)
        exit(status)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AutomationRequest {
    func perform(
        claim: ServerClaim?, sessions: SessionRegistry, observations: TurnQueue<ProcessInstance>, portLifetime: Duration = .seconds(2), clock: some Clock<Duration> & Sendable = ContinuousClock()
    ) async throws -> RPCServer.Response {
        try Task.checkCancellation()
        let matching: @Sendable () -> NSPredicate = { claim?.predicate ?? NSPredicate(value: true) }
        let predicate = matching()
        func console<Value>(_ subject: String, _ value: () async throws -> Value) async throws -> Value {
            try LoginSession.require(subject)
            return try await value()
        }
        return switch self {
        case .subscribe: await Self.subscribe(claim: claim, matching: matching, sessions: sessions, portLifetime: portLifetime)
        case .installations(let name):
            switch await Installation.search(
                NSCompoundPredicate(andPredicateWithSubpredicates: [
                    predicate, NSPredicate(format: "%K CONTAINS[cd] %@ OR %K CONTAINS[cd] %@", NSMetadataItemDisplayNameKey, name, NSMetadataItemFSNameKey, name)
                ]), in: []
            ).first(where: { _ in true }) {
            case let found?: .value(ClaimedListing(found))
            case nil: throw DomainError<ApplicationReason>(subject: name, reason: .refused)
            }
        case .installation(let url): try .value(ClaimedInstallation(Installation(at: url, matching: predicate)))
        case .pasteboard(let content): try await .value(Pasteboard(.general, reading: content))
        case .watch(let process, let mode):
            .value(
                try await observations.perform(for: process, cancellation: .shield) {
                    let live = { () throws(DomainError<AutomationReason>) in
                        try Result { () throws(Errno) in try ProcessInstance(of: process.pid) }.flatMap { current -> Result<Void, Errno> in current == process ? .success(()) : .failure(.noSuchProcess)
                        }.mapError { error in DomainError<AutomationReason>(subject: process.rawValue, reason: error == .noSuchProcess ? .absent : .system(error)) }.get()
                    }
                    let session = try await sessions.resolve(process, matching: matching)
                    let snapshot = try await RunningApplication.Snapshot(
                        session.instance, state: session.current, language: session.language, usage: Result { () throws(Errno) in try ResourceUsage(of: process) },
                        powerAssertions: Result { () throws(DomainError<HostReason>) in try SystemSleep.assertions(of: process) })
                    try live()
                    await session.watch(mode)
                    try live()
                    return snapshot
                })
        case .release(let process):
            .value(
                try await observations.perform(for: process, cancellation: .shield) { () async -> (any Encodable & Sendable)? in
                    await sessions.release(process)
                    return nil
                })
        case .interface(let process, let scope, let known): try await .value(sessions.resolve(process, matching: matching).interface(scope, known: known))
        case .intern(let process, let locators): try await .value(sessions.resolve(process, matching: matching).intern(locators))
        case .installationsOpening(let document): try await .value(ClaimedListing(Installation.opening(document, matching: predicate)))
        case .launch(let url, let documents, let arguments, let environment, let new, let opening):
            try .stream(sessions.launch(Installation(at: url, matching: predicate), opening: documents, with: opening, arguments: arguments, environment: environment, newInstance: new).map(\.self))
        case .act(let process, let steps, let record): try await .value(sessions.resolve(process, matching: matching).perform(steps, record: record))
        case .activate(let process): try await .value(sessions.resolve(process, matching: matching).activate())
        case .quit(let process, let mode): try await .value(QuitResult(sessions.resolve(process, matching: matching).quit(mode)))
        case .dictionary(let url): try await .value(sessions.dictionaries.dictionary(of: Installation(at: url, matching: predicate)))
        case .execute(let process, let arguments): try await .value(ExecuteResult(sessions.resolve(process, matching: matching).execute(arguments: arguments)))
        case .capture(let process, let source, let longestSide, .still(let annotations, let text)):
            try await .value(
                console("capture") {
                    let captured = try await sessions.resolve(process, matching: matching).capture(source, longestSide: longestSide, annotations: annotations, recognizeText: text ?? false)
                    return CaptureResult(frames: captured.frames.map(EncodedResult.init), restored: captured.restored)
                })
        case .capture(let process, let source, let longestSide, .recording(let keyFrameLimit, let duration, let movie)):
            try await .value(
                console("recording") {
                    let recorded = try await sessions.resolve(process, matching: matching).record(
                        Recording.Options(source: source, longestSide: longestSide, keyFrameLimit: keyFrameLimit, movie: movie)
                    ) { (_: @escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) in
                        try await DomainError<AutomationReason>.catching(subject: "recording") { try await clock.sleep(for: duration.duration) }
                    }
                    try recorded.value.get()
                    return CaptureResult(frames: try recorded.frames.get(), restored: recorded.restored)
                })
        case .screen(let longestSide): try await .value(CaptureResult(frames: console("capture") { try await Capture.screen(longestSide: longestSide) }.map(EncodedResult.init), restored: nil))
        case .scale(let image, let longestSide): try .value(Scaled(Capture.scale(image, longestSide: longestSide)))
        case .diagnostics(let application, let folders, let since, let limit, let find):
            try await .value(
                sessions.diagnostics(
                    application: application.map { application in (application.url, application.instance) }, folders: folders, since: since?.duration, limit: Int(clamping: limit), find: find,
                    matching: matching))
        }
    }

    private static func subscribe(claim: ServerClaim?, matching: @Sendable () -> NSPredicate, sessions: SessionRegistry, portLifetime: Duration) async -> RPCServer.Response {
        let claimed: @Sendable (NSRunningApplication) -> Bool = { application in claim.map { claim in claim.matches(application) } ?? true }
        let listings = await Installation.search(matching(), in: FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask)).map { listing in
            [Pushed.installations(ClaimedListing(listing))]
        }
        let ports: [ProcessInstance: (at: ContinuousClock.Instant, status: InstanceState.Activity.Status, read: Result<[in_port_t], Errno>)] = [:]
        let instances = sessions.states(of: claimed).reductions(into: (ports: ports, pushed: [Pushed]())) { held, states in
            let now: ContinuousClock.Instant = .now
            let listed = states.map { listed in
                listed.map { instance, tracked in
                    (
                        instance: instance, tracked: tracked,
                        ports: tracked.state.running.map { activity in
                            held.ports[instance.process].flatMap { cached in cached.status == activity.status && cached.at.duration(to: now) < portLifetime ? cached : nil } ?? (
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
                            Result { () throws(DomainError<AutomationReason>) in
                                try entries.map { entry in
                                    Result { () throws(DomainError<AutomationReason>) in
                                        try RunningApplication.Snapshot(entry.instance, state: entry.tracked.state, language: entry.tracked.language, listeningPorts: entry.ports?.read)
                                    }
                                }.filter { snapshot in snapshot[case: \.failure]?.reason != .absent }.map { snapshot throws(DomainError<AutomationReason>) in try snapshot.get() }
                            }
                        }))
            ]
        }.map(\.pushed)
        let reports = sessions.reports(of: claimed).map { batch -> [Pushed] in
            batch.events.filter { event in event[case: \.success]?.isPushed ?? true }.map { event in Pushed.changed(read: EncodedResult(event)) } + batch.observations.map(Pushed.observed)
        }
        let logins = LoginSession.changes(from: sessions).map { session in [Pushed.session(read: EncodedResult(session))] }
        return .chunks(merge(listings, instances, merge(reports, logins)).map { batch in batch as [any Encodable & Sendable] })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

package enum AutomationServer {
    @MainActor package static func main(cachedDefinition: @escaping @Sendable (Installation) -> URL? = { _ in nil }) -> Never {
        let serving: Result<Void, Errno>? =
            Result { () throws(Errno) in try FileDescriptor.standardInput.stat() }.map { stat in [FileType.fifo, .socket].contains(stat.type) } == .success(true)
            ? Result { () throws(Errno) in try ProcessResponsibility.disclaim() } : nil
        let termination = Termination()
        NSApplication.shared.delegate = termination
        Task {
            let identity = AppIdentity.current
            let telemetry = Telemetry.bootstrap(
                scopes: [AutomationRequest.self],
                configuration: Telemetry.Configuration(
                    serviceName: identity.identifier, logsDirectory: identity.logs, serviceVersion: identity.version, settings: identity.settings,
                    diagnostics: Telemetry.SettingsDiagnostics(
                        registerAccepted: identity.unrecognized.key(_:accepting:), reportUnrecognized: identity.unrecognized.add(variable:value:accepted:),
                        logUnrecognized: identity.unrecognized.log(to:)),
                    preferences: Telemetry.PreferenceSync(
                        initial: identity.preferences, file: URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist"), sync: identity.syncPreferences)))
            let logger = Logger(label: String(reflecting: AutomationRequest.self))
            var context = InstrumentationContext.topLevel
            InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &context, using: EnvironmentCarrier())
            let declared = Result { () throws(DomainError<ApplicationReason>) in try LaunchdService.declared() }
            let registration = ClosureService {
                let services = try declared.get()
                let refused = AggregateError(
                    await withTaskGroup { group in
                        services.forEach { service in group.addTask { await Result { () async throws(DomainError<ApplicationReason>) in try await service.register() }.error } }
                        return await Array(group.compactMap(\.self))
                    })
                switch refused {
                case let refused? where refused.errors.allSatisfy({ failure in failure.reason.is(\.requiresApproval) }):
                    SMAppService.openSystemSettingsLoginItems()
                    logger.notice("approval required", error: refused)
                case let refused?: throw refused
                case nil: ()
                }
            }
            let (primary, companions): (ClosureService, [ServiceGroupConfiguration.ServiceConfiguration]) =
                switch serving {
                case let disclaimed?:
                    (
                        ClosureService {
                            try disclaimed.get()
                            let claim = try ServerClaim.declared(by: Installation(at: Bundle.main.bundleURL))
                            let observations = TurnQueue<ProcessInstance>()
                            let (input, output) = (DispatchQueue(label: "\(AutomationRequest.self).input"), DispatchSerialQueue(label: "\(AutomationRequest.self).output"))
                            do throws(DomainError<RPCReason>) {
                                try await SessionRegistry.withSessions(cachedDefinition: cachedDefinition) { sessions throws(DomainError<RPCReason>) in
                                    try await RPCServer.serve(
                                        reading: JSONLines.chunks(DispatchIO(type: .stream, fileDescriptor: FileDescriptor.standardInput.rawValue, queue: input) { _ in }.chunks(on: input))
                                            .cancelOnGracefulShutdown(), writing: { line in _ = try await withTaskExecutorPreference(output) { try FileDescriptor.standardOutput.writeAll(line) } },
                                        onDrop: { failure in logger.debug("dropped", error: failure) },
                                        { (request: AutomationRequest) in try await request.perform(claim: claim, sessions: sessions, observations: observations) })
                                }
                            } catch  where error.reason == .cancelled { logger.info("canceled") }
                        }, [ServiceGroupConfiguration.ServiceConfiguration(service: MetricKitReports(to: logger)), .init(service: SoftwareUpdate())]
                    )
                case nil:
                    (
                        FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask).map(\.standardizedFileURL).contains(
                            Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL) ? registration : ClosureService { logger.notice("service registration skipped") }, []
                    )
                }
            let ending = [primary, ClosureService { _ = await termination.quits.stream.cancelOnGracefulShutdown().first { _ in true } }].map { service in
                ServiceGroupConfiguration.ServiceConfiguration(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
            }
            do {
                var configuration = ServiceGroupConfiguration(
                    services: [ServiceGroupConfiguration.ServiceConfiguration(service: telemetry)] + companions + ending, gracefulShutdownSignals: [.sigterm, .sigint], logger: logger)
                configuration.maximumGracefulShutdownDuration = try declared.get().compactMap(\.boundedExitTimeout).min().map { duration in duration / 2 }
                try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() }
                termination.end(EXIT_SUCCESS)
            } catch {
                logger.critical("failed", error: error)
                termination.end(EXIT_FAILURE)
            }
        }
        NSApplication.shared.run()
        exit(EXIT_SUCCESS)
    }
}
