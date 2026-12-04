import AppKit
package import Automation
import CDarwin
import CasePathsCore
import Encoding
package import Foundation
import Launchd
import Logging
import Privacy
import RPC
import ServiceLifecycle
import ServiceManagement
import System
import Telemetry
import Tracing
import UnixSignals
import Updater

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
        if asked { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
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
            let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let status = processDisclaimAndExec(executable: executable, arguments: CommandLine.arguments)
            if status != 0 { throw Errno(rawValue: status) }
        }
        let (quits, quit) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let termination = Termination(quit: quit)
        NSApplication.shared.delegate = termination
        Task { termination.end(await serve(serving: serving, disclaimed: disclaimed, quits: quits, cachedDefinition: cachedDefinition)) }
        NSApplication.shared.run()
        exit(EXIT_SUCCESS)
    }

    private static func registrationService(
        agents: Result<[LaunchAgent], LaunchdFailure>,
        identity: ProgramIdentity,
        logger: Logger,
    ) -> ClosureService {
        let installed: Bool = FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask).map(\.standardizedFileURL).contains(
            Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL
        )
        return ClosureService {
            guard installed else { return logger.notice("agent registration skipped") }
            do {
                let declared = try agents.get()
                let registered: [Result<Void, LaunchdFailure>] = await withTaskGroup(of: Result<Void, LaunchdFailure>.self) { group in
                    for agent in declared { group.addTask { await Result { () async throws(LaunchdFailure) in try await agent.register(for: identity) } } }
                    var outcomes: [Result<Void, LaunchdFailure>] = []
                    for await outcome in group { outcomes.append(outcome) }
                    return outcomes
                }
                _ = try AggregateError.traverse(registered) { outcome in outcome.aggregated(\.self) }.get()
            } catch let refused as AggregateError<LaunchdFailure> where refused.errors.allSatisfy({ failure in failure.reason.is(\.awaitsLoginItemApproval) }) {
                SMAppService.openSystemSettingsLoginItems()
                logger.notice("approval required", error: refused)
            }
        }
    }

    private static func requestService(
        disclaimed: Result<Void, Errno>,
        identity: ProgramIdentity,
        logger: Logger,
        cachedDefinition: @escaping @Sendable (Installation) -> URL?,
    ) -> ClosureService {
        ClosureService { @MainActor in
            do {
                try disclaimed.get()
                let claim = try Installation(at: Bundle.main.bundleURL).claim
                do { try Permission.requestMissing(for: identity) } catch { logger.notice("missing permissions", error: error) }
                do { try PermittedFrontList.recover() } catch { logger.error("front list recovery failed", error: error) }
                let updater = Updater()
                let dictionaries = ScriptingDictionaries(cachedDefinition: cachedDefinition)
                let sessions = SessionRegistry()
                defer { extendLifetime(updater) }
                let calls = DispatchQueue(label: "\(AutomationRequest.self).calls", attributes: .concurrent)
                let output = DispatchSerialQueue(label: "\(AutomationRequest.self).output")
                let matching: @Sendable () -> NSPredicate = { claim?.predicate ?? NSPredicate(value: true) }
                let served = await Result {
                    try await RPCServer.serve(
                        reading: FileHandle.standardInput.bytes.jsonLines.cancelOnGracefulShutdown(),
                        writing: { line in _ = try await withTaskExecutorPreference(output) { try FileDescriptor.standardOutput.writeAll(line) } },
                        onDrop: { failure in logger.debug("dropped", error: failure) },
                        { (request: AutomationRequest) in
                            try await withTaskExecutorPreference(calls) {
                                try await request.perform(matching: matching, dictionaries: dictionaries, sessions: sessions)
                            }
                        },
                    )
                }
                await withTaskCancellationShield { await sessions.finish() }
                try served.get()
            } catch let failure as RPCFailure where failure.reason.is(\.cancelled) {
                logger.info("canceled")
            }
        }
    }

    private static func serve(serving: Bool, disclaimed: Result<Void, Errno>, quits: AsyncStream<Void>, cachedDefinition: @escaping @Sendable (Installation) -> URL?) async -> Int32 {
        let identity = ProgramIdentity.current
        let telemetry = identity.telemetry(scopes: [AutomationRequest.self])
        let logger = Logger(label: String(reflecting: AutomationRequest.self))
        var context = InstrumentationContext.topLevel
        InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &context, using: EnvironmentCarrier())
        let agents = Result { () throws(LaunchdFailure) in try LaunchAgent.declared(in: Bundle.main.bundleURL) }
        let primary =
            serving
            ? requestService(disclaimed: disclaimed, identity: identity, logger: logger, cachedDefinition: cachedDefinition)
            : registrationService(agents: agents, identity: identity, logger: logger)
        let quitting = ClosureService { _ = await quits.cancelOnGracefulShutdown().first { _ in true } }
        let services: [ServiceGroupConfiguration.ServiceConfiguration] =
            [ServiceGroupConfiguration.ServiceConfiguration(service: telemetry)]
            + (serving ? [.init(service: MetricKitReports(to: logger))] : [])
            + [primary, quitting].map { service in
                ServiceGroupConfiguration.ServiceConfiguration(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
            }
        do {
            var configuration = ServiceGroupConfiguration(services: services, gracefulShutdownSignals: [.sigterm, .sigint], logger: logger)
            configuration.maximumGracefulShutdownDuration = try agents.get().compactMap(\.exitTimeOut).min().map { (bound: Duration) -> Duration in bound / 2 }
            try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() }
            return EXIT_SUCCESS
        } catch {
            logger.critical("failed", error: error)
            return EXIT_FAILURE
        }
    }
}
