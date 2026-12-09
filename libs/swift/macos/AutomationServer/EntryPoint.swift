import AppKit
package import Applications
import Automation
import CasePathsCore
import Dispatch
import Encoding
package import Foundation
import Launchd
import Logging
import OrderedCollections
import Privacy
import Processes
import RPC
import ServiceLifecycle
import Synchronization
import System
import Telemetry
import Tracing
import UnixSignals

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

final class ObservationRequests: Sendable {
    private typealias Waiter = CheckedContinuation<Void, CancellationError>

    private let turns: Mutex<[ProcessInstance: OrderedDictionary<UUID, Waiter>]> = Mutex([:])

    func perform(
        for process: ProcessInstance,
        _ operation: () async throws -> RPCServer.Response,
    ) async throws -> RPCServer.Response {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: Waiter) in
                let ready: Result<Void, CancellationError>? = turns.withLock { held in
                    guard !Task.isCancelled else { return .failure(CancellationError()) }
                    if held[process] != nil {
                        held[process]?[id] = waiter
                        return nil
                    }
                    held[process] = [:]
                    return .success(())
                }
                if let ready { waiter.resume(with: ready) }
            }
        } onCancel: {
            let pending = self.turns.withLock { held in held[process]?.removeValue(forKey: id) }
            pending?.resume(throwing: CancellationError())
        }
        defer {
            let next = turns.withLock { held -> Waiter? in
                if held[process]?.isEmpty == false { return held[process]?.removeFirst().value }
                held[process] = nil
                return nil
            }
            next?.resume()
        }
        try Task.checkCancellation()
        let outcome = await withTaskCancellationShield { await Result { try await operation() } }
        try Task.checkCancellation()
        return try outcome.get()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

package enum AutomationServer {
    @MainActor
    package static func main(cachedDefinition: @escaping @Sendable (Installation) -> URL? = { _ in nil }) -> Never {
        let serving = Result { () throws(Errno) in try FileDescriptor.standardInput.stat() }.map { stat in [FileType.fifo, .socket].contains(stat.type) } == .success(true)
        let disclaimed: Result<Void, Errno> = Result { () throws(Errno) in
            guard serving else { return }
            try ProcessInstance.disclaimResponsibility()
        }
        let (quits, quit) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let termination = Termination(quit: quit)
        NSApplication.shared.delegate = termination
        Task { termination.end(await serve(serving: serving, disclaimed: disclaimed, quits: quits, cachedDefinition: cachedDefinition)) }
        NSApplication.shared.run()
        exit(EXIT_SUCCESS)
    }

    private static func registrationService(services: Result<[LaunchdService], LaunchdFailure>, logger: Logger) -> ClosureService {
        let installed: Bool = FileManager.default.urls(for: .applicationDirectory, in: .allDomainsMask).map(\.standardizedFileURL).contains(
            Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL
        )
        return ClosureService {
            guard installed else { return logger.notice("service registration skipped") }
            let declared: [LaunchdService] = try services.get()
            let failures: [LaunchdFailure] = await withTaskGroup(of: LaunchdFailure?.self) { group in
                for service in declared {
                    group.addTask { () async -> LaunchdFailure? in
                        do throws(LaunchdFailure) { try await service.register() } catch { return error }
                        return nil
                    }
                }
                return await group.compactMap(\.self).reduce(into: []) { failures, failure in failures.append(failure) }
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
            do { try ForegroundGrant.recover() } catch { logger.error("front list recovery failed", error: error) }
            let dictionaries = ScriptingDictionaries(cachedDefinition: cachedDefinition)
            let sessions = SessionRegistry()
            let observations = ObservationRequests()
            let calls = DispatchQueue(label: "\(AutomationRequest.self).calls", attributes: .concurrent)
            let output = DispatchSerialQueue(label: "\(AutomationRequest.self).output")
            let served = await Result { () async throws(RPCFailure) in
                try await RPCServer.serve(
                    reading: JSONLines.chunks(standardInputChunks(), maxBytes: .max).cancelOnGracefulShutdown(),
                    writing: { line in _ = try await withTaskExecutorPreference(output) { try FileDescriptor.standardOutput.writeAll(line) } },
                    onDrop: { failure in logger.debug("dropped", error: failure) },
                    { (request: AutomationRequest) in
                        try await withTaskExecutorPreference(calls) {
                            try await request.perform(claim: claim, dictionaries: dictionaries, sessions: sessions, observations: observations)
                        }
                    },
                )
            }
            await withTaskCancellationShield { await sessions.finish() }
            do throws(RPCFailure) { try served.get() } catch  where error.reason.is(\.cancelled) { logger.info("canceled") }
        }
    }

    private static func serve(serving: Bool, disclaimed: Result<Void, Errno>, quits: AsyncStream<Void>, cachedDefinition: @escaping @Sendable (Installation) -> URL?) async -> Int32 {
        let telemetry = Telemetry.bootstrap(scopes: [AutomationRequest.self])
        let logger = Logger(label: String(reflecting: AutomationRequest.self))
        var context = InstrumentationContext.topLevel
        InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &context, using: EnvironmentCarrier())
        let declared = Result { () throws(LaunchdFailure) in try LaunchdService.declared() }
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
                if error != 0 {
                    if error == Errno.canceled.rawValue {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: Errno(rawValue: error))
                    }
                } else if done {
                    continuation.finish()
                }
            }
        }
    }
}
