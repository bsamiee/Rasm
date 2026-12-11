internal import AppKit
package import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Dispatch
internal import Encoding
internal import Errors
package import Foundation
internal import Logging
internal import Privacy
internal import Processes
internal import RPC
internal import ServiceLifecycle
internal import System
internal import Telemetry
internal import Tracing
internal import Trust
internal import UnixSignals

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class Termination: NSObject, NSApplicationDelegate {
    private let quit: AsyncStream<Void>.Continuation
    private var asked: Bool = false

    init(quit: AsyncStream<Void>.Continuation) {
        self.quit = quit
        super.init()
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        asked = true
        quit.yield()
        return .terminateLater
    }

    func end(_ status: Int32) -> Never {
        if asked, status == EXIT_SUCCESS { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
        exit(status)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

package enum AutomationServer {
    @MainActor
    package static func main(cachedDefinition: @escaping @Sendable (Installation) -> URL? = { _ in nil }) -> Never {
        let serving = Result { () throws(Errno) in try FileDescriptor.standardInput.stat() }.map { stat in [FileType.fifo, .socket].contains(stat.type) } == .success(true)
        let disclaimed: Result<Void, Errno> = Result { () throws(Errno) in
            guard serving else { return }
            try ProcessResponsibility.disclaim()
        }
        let (quits, quit) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let termination = Termination(quit: quit)
        NSApplication.shared.delegate = termination
        Task { termination.end(await serve(serving: serving, disclaimed: disclaimed, quits: quits, cachedDefinition: cachedDefinition)) }
        NSApplication.shared.run()
        exit(EXIT_SUCCESS)
    }

    private static func registrationService(services: Result<[LaunchdService], DomainError<ApplicationReason>>, logger: Logger) -> ClosureService {
        let installed: Bool = FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask).map(\.standardizedFileURL).contains(
            Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL
        )
        return ClosureService {
            guard installed else {
                logger.notice("service registration skipped")
                return
            }
            let declared: [LaunchdService] = try services.get()
            let outcomes: [Result<Void, DomainError<ApplicationReason>>] = await withTaskGroup { group in
                for service in declared {
                    group.addTask { await Result { () async throws(DomainError<ApplicationReason>) in try await service.register() } }
                }
                return await Array(group)
            }
            let failures: [DomainError<ApplicationReason>] = outcomes.compactMap { outcome in
                switch outcome {
                    case .success: nil
                    case .failure(let error): error
                }
            }
            switch AggregateError(failures) {
                case nil:
                    break
                case let refused? where refused.errors.allSatisfy({ failure in failure.reason.is(\.requiresApproval) }):
                    LaunchdService.openLoginItemsSettings()
                    logger.notice("approval required", error: refused)
                case let refused?:
                    throw refused
            }
        }
    }

    private static func requestService(
        disclaimed: Result<Void, Errno>,
        logger: Logger,
        cachedDefinition: @escaping @Sendable (Installation) -> URL?,
    ) -> ClosureService {
        ClosureService {
            try disclaimed.get()
            let claim = try Installation(at: Bundle.main.bundleURL).infoPlistValue(ServerClaim.self, forKey: ServerClaim.infoKey)
            let foregroundState = FilePath(URL.temporaryDirectory.path(percentEncoded: false))
            do { try ForegroundGrant.recover(stateDirectory: foregroundState) } catch { logger.error("front list recovery failed", error: error) }
            let dictionaries = ScriptingDictionaries(cachedDefinition: cachedDefinition)
            let sessions = SessionRegistry(
                stateDirectory: AppIdentity.current.state,
                foregroundGrant: ForegroundGrant(stateDirectory: foregroundState),
            )
            let observations = TurnQueue<ProcessInstance>()
            let output = DispatchSerialQueue(label: "\(AutomationRequest.self).output")
            let served = await Result { () async throws(DomainError<RPCReason>) in
                try await RPCServer.serve(
                    reading: JSONLines.chunks(standardInputChunks(), maxBytes: .max).cancelOnGracefulShutdown(),
                    writing: { line in _ = try await withTaskExecutorPreference(output) { try FileDescriptor.standardOutput.writeAll(line) } },
                    onDrop: { failure in logger.debug("dropped", error: failure) },
                    { (request: AutomationRequest) in
                        try await request.perform(claim: claim, dictionaries: dictionaries, sessions: sessions, observations: observations)
                    },
                )
            }
            await withTaskCancellationShield { await sessions.finish() }
            do throws(DomainError<RPCReason>) { try served.get() } catch  where error.reason.is(\.cancelled) { logger.info("canceled") }
        }
    }

    private static func serve(serving: Bool, disclaimed: Result<Void, Errno>, quits: AsyncStream<Void>, cachedDefinition: @escaping @Sendable (Installation) -> URL?) async -> Int32 {
        let identity = AppIdentity.current
        let telemetry = Telemetry.bootstrap(
            scopes: [AutomationRequest.self],
            configuration: Telemetry.Configuration(
                serviceName: identity.identifier,
                logsDirectory: identity.logs,
                serviceVersion: identity.version,
                settings: identity.settings,
                diagnostics: Telemetry.SettingsDiagnostics(
                    registerAccepted: { key, values in identity.unrecognized.key(key, accepting: values) },
                    reportUnrecognized: { variable, value, accepted in identity.unrecognized.add(variable: variable, value: value, accepted: accepted) },
                    logUnrecognized: { logger in identity.unrecognized.log(to: logger) },
                ),
                preferences: Telemetry.PreferenceSync(
                    initial: identity.preferences,
                    file: URL.libraryDirectory.appending(components: "Preferences", "\(identity.identifier).plist"),
                    sync: { previous in identity.syncPreferences(previous: previous) },
                ),
            ),
        )
        let logger = Logger(label: String(reflecting: AutomationRequest.self))
        var context = InstrumentationContext.topLevel
        InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &context, using: EnvironmentCarrier())
        let declared = Result { () throws(DomainError<ApplicationReason>) in try LaunchdService.declared() }
        let primary =
            serving
            ? requestService(disclaimed: disclaimed, logger: logger, cachedDefinition: cachedDefinition)
            : registrationService(services: declared, logger: logger)
        let permissions = ClosureService {
            do { try await Permission.request([.accessibility, .screenCapture]) } catch { logger.notice("missing permissions", error: error) }
        }
        let updater = ClosureService { @MainActor in
            let update = SoftwareUpdate()
            defer { extendLifetime(update) }
            try await gracefulShutdown()
        }
        let quitting = ClosureService { _ = await quits.cancelOnGracefulShutdown().first { _ in true } }
        let services: [ServiceGroupConfiguration.ServiceConfiguration] =
            [ServiceGroupConfiguration.ServiceConfiguration(service: telemetry)]
            + (serving ? [.init(service: MetricKitReports(to: logger)), .init(service: updater), .init(service: permissions, successTerminationBehavior: .ignore)] : [])
            + [primary, quitting].map { service in
                ServiceGroupConfiguration.ServiceConfiguration(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
            }
        do {
            var configuration = ServiceGroupConfiguration(services: services, gracefulShutdownSignals: [.sigterm, .sigint], logger: logger)
            let exitTimeout = try declared.get().compactMap(\.boundedExitTimeout).min()
            configuration.maximumGracefulShutdownDuration = exitTimeout.map { duration in duration / 2 }
            try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() }
            return EXIT_SUCCESS
        } catch {
            logger.critical("failed", error: error)
            return EXIT_FAILURE
        }
    }

    private static func standardInputChunks() -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            let queue = DispatchQueue(label: "\(AutomationRequest.self).input")
            let io = DispatchIO(type: .stream, fileDescriptor: FileDescriptor.standardInput.rawValue, queue: queue) { _ in }
            io.setLimit(lowWater: 1)
            io.setLimit(highWater: 64 << 10)
            continuation.onTermination = { _ in io.close(flags: .stop) }
            io.read(offset: 0, length: .max, queue: queue) { done, data, error in
                if let data, !data.isEmpty { continuation.yield(Data(data)) }
                switch (error, done) {
                    case (Errno.canceled.rawValue, _), (0, true): continuation.finish()
                    case (0, false): break
                    case (let code, _): continuation.finish(throwing: Errno(rawValue: code))
                }
            }
        }
    }
}
