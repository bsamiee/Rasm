internal import AppKit
internal import Concurrency
internal import AsyncAlgorithms
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Instrumentation
internal import Logging
public import ServiceLifecycle
internal import System
internal import UnixSignals
internal import Processes

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public enum AppLifecycle {
    public enum Observability: Sendable {
        case process(logRetention: Duration = .seconds(86_400))
        case inherited
    }

    private static var processObservabilityInstalled = false

    public static func main(
        scopes: [Any.Type], registering: @escaping @MainActor ([LaunchdService]) throws -> [LaunchdService] = { _ in [] }, observability: Observability = .process(),
        updates: SoftwareUpdate? = .automatic, disclaimingResponsibility: Bool = false, maximumShutdownDuration: Duration? = nil, _ services: @escaping @MainActor () throws -> [any Service]
    ) -> Never {
        switch Result(catching: { () throws(HostingError) in try disclaim(disclaimingResponsibility) }) {
        case .failure(let error):
            _ = try? FileDescriptor.standardError.writeAll(Data("\(error)\n".utf8))
            exit(EXIT_FAILURE)
        case .success: break
        }
        let app = NSApplication.shared
        let delegate = Delegate { delegate in
            let loggerScope = scopes.first ?? Self.self
            let hosted = await Result { () async throws(HostingError) in
                try await host(
                    scopes: scopes, registering: registering, observability: observability, updates: updates, maximumShutdownDuration: maximumShutdownDuration, quitting: delegate.quitting, services)
            }
            switch hosted {
            case .success: delegate.finish(in: app)
            case .failure(let failure):
                Logger(label: String(reflecting: loggerScope)).critical("Application service failed", error: failure)
                exit(EXIT_FAILURE)
            }
        }
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        exit(EXIT_SUCCESS)
    }

    public static func run(
        scopes: [Any.Type], registering: @MainActor ([LaunchdService]) throws -> [LaunchdService] = { _ in [] }, observability: Observability = .process(), updates: SoftwareUpdate? = .automatic,
        disclaimingResponsibility: Bool = false, maximumShutdownDuration: Duration? = nil, _ services: @MainActor () throws -> [any Service]
    ) async throws(HostingError) {
        try disclaim(disclaimingResponsibility)
        try await host(scopes: scopes, registering: registering, observability: observability, updates: updates, maximumShutdownDuration: maximumShutdownDuration, quitting: nil, services)
    }

    private static func host(
        scopes: [Any.Type], registering: @MainActor ([LaunchdService]) throws -> [LaunchdService], observability: Observability, updates: SoftwareUpdate?, maximumShutdownDuration: Duration?,
        quitting: AsyncStream<Void>?, _ services: @MainActor () throws -> [any Service]
    ) async throws(HostingError) {
        let telemetry: (any Service)?
        switch observability {
        case .process where processObservabilityInstalled: throw HostingError(.observabilityInstalled)
        case .process(let logRetention):
            processObservabilityInstalled = true
            telemetry = Telemetry.bootstrap(scopes: scopes, identity: .current, logRetention: logRetention)
        case .inherited: telemetry = nil
        }
        let logger = Logger(label: String(reflecting: scopes.first ?? Self.self))
        let declared = try LaunchdService.declared()
        let registration = try HostingError.catching { try registering(declared) }
        let application = try HostingError.catching { try services() }
        let updater: [any Service] = (application.isEmpty ? nil : updates).map { [$0] } ?? []
        let companions: [any Service] = (application.isEmpty || telemetry == nil ? [] : [MetricKitReports(to: logger), diagnostics(to: logger)]) + updater
        let installation = ClosureService { try await register(registration, to: logger) }
        let stop = quitting.map { notifications in ClosureService { _ = await notifications.cancelOnGracefulShutdown().first { _ in true } } }
        let terminate: [any Service] = application + [stop].compactMap(\.self)
        let primary = application.isEmpty ? terminate + [installation] : terminate
        let held = ([telemetry].compactMap(\.self) + companions).map { ServiceGroupConfiguration.ServiceConfiguration(service: $0) }
        let background = application.isEmpty ? [] : [ServiceGroupConfiguration.ServiceConfiguration(service: installation, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore)]
        let managed = primary.map { service in
            ServiceGroupConfiguration.ServiceConfiguration(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        var configuration = ServiceGroupConfiguration(services: held + background + managed, gracefulShutdownSignals: [.sigterm, .sigint], logger: logger)
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
        let ownTimeouts = declared.compactMap { service in service.declaration?.executable.url.resolvingSymlinksInPath().standardizedFileURL == executable ? service.boundedExitTimeout : nil }
        configuration.maximumGracefulShutdownDuration = (ownTimeouts + [maximumShutdownDuration].compactMap(\.self)).min()
        var context: InstrumentationContext
        switch InstrumentationContext.current {
        case let inherited?: context = inherited
        case nil:
            context = .topLevel
            InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &context, using: EnvironmentCarrier())
        }
        try await HostingError.catching { try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() } }
    }

    private static func disclaim(_ required: Bool) throws(HostingError) { try HostingError.catching(as: HostingError.Reason.system) { () throws(Errno) in try (required ? ProcessResponsibility.disclaim : nil)?() } }

    private static func register(_ services: [LaunchdService], to logger: Logger) async throws(HostingError) {
        let result = await services.concurrentMap { service in await Result { () async throws(HostingError) in try await service.register() } }
        let approvals = result.count { outcome in (try? outcome.get()) == .requestedApproval }
        switch approvals {
        case 1...:
            LaunchdService.openSettings()
            logger.notice("Login item approval required", metadata: ["registrations": .stringConvertible(approvals)])
        default: break
        }
        let failures = result.compactMap { outcome -> HostingError? in
            switch outcome {
            case .failure(let failure): failure
            case .success: nil
            }
        }
        failures.forEach { logger.error("Launchd service registration failed", error: $0) }
        _ = try AggregateError(failures).map { failures throws(HostingError) in throw HostingError(.aggregate(failures)) }
    }

    private static func diagnostics(to logger: Logger) -> ClosureService {
        let watchdog = MainThreadWatchdog()
        return ClosureService {
            logCrashReports(to: logger)
            await watchdog.samples().cancelOnGracefulShutdown().forEach { sample in
                let stack = sample.frames.map { frame in frame.symbol ?? "0x\(String(frame.address, radix: 16))" }.joined(separator: "\n")
                logger.warning(
                    "Main thread stalled",
                    metadata: ["duration": "\(sample.observedLatency, privacy: .public)", "threshold": "\(sample.threshold, privacy: .public)", "stack": "\(stack, privacy: .private)"])
            }
            try await gracefulShutdown()
        }
    }

    private nonisolated static func logCrashReports(to logger: Logger) {
        let defaults = UserDefaults.standard
        let scan = CrashReportMonitor().scan(since: defaults.object(forKey: CrashReportMonitor.sinceKey) as? Date)
        defaults.set(scan.scannedAt, forKey: CrashReportMonitor.sinceKey)
        scan.failures.forEach { logger.warning("Crash report read failed", error: $0) }
        scan.reports.forEach { entry in
            switch entry.json {
            case .success(let json): logger.critical("Previous crash report", metadata: ["file": "\(entry.report.url.lastPathComponent, privacy: .public)", "report": "\(json, privacy: .private)"])
            case .failure(let error): logger.warning("Crash report encode failed", error: error)
            }
        }
    }
}

@MainActor private final class Delegate: NSObject, NSApplicationDelegate {
    private let requests = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let launch: @MainActor (Delegate) async -> Void
    private enum State { case running, waitingForServices, readyToTerminate }
    private var state = State.running

    init(launch: @escaping @MainActor (Delegate) async -> Void) { self.launch = launch }

    var quitting: AsyncStream<Void> { requests.stream }

    func applicationDidFinishLaunching(_: Notification) { Task { await launch(self) } }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        switch state {
        case .running:
            state = .waitingForServices
            requests.continuation.yield()
            return .terminateLater
        case .waitingForServices: return .terminateLater
        case .readyToTerminate: return .terminateNow
        }
    }

    func finish(in application: NSApplication) {
        requests.continuation.finish()
        switch exchange(&state, with: .readyToTerminate) {
        case .running: application.terminate(nil)
        case .waitingForServices: application.reply(toApplicationShouldTerminate: true)
        case .readyToTerminate: break
        }
    }
}
