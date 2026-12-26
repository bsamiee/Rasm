public import AppKit
internal import CasePathsCore
internal import Concurrency
internal import Encoding
public import Files
internal import Foundation
internal import Instrumentation
public import Logging
internal import MemberwiseInit
internal import OTelSemanticConventions
internal import Processes
public import ServiceLifecycle
internal import ServiceManagement
internal import System
public import UnixSignals

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class Delegate: NSObject, NSApplicationDelegate {
    private enum State {
        case running
        case waitingForServices
        case readyToTerminate
    }

    private let requests = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let prepare: @MainActor (NSApplication) -> Void
    private let launch: @MainActor (Delegate) async -> Void
    private var state = State.running

    init(preparing prepare: @escaping @MainActor (NSApplication) -> Void, launch: @escaping @MainActor (Delegate) async -> Void) { (self.prepare, self.launch) = (prepare, launch) }

    var quitting: AsyncStream<Void> { requests.stream }

    func applicationWillFinishLaunching(_: Notification) { prepare(.shared) }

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
        let complete: (() -> Void)? =
            switch exchange(&state, with: .readyToTerminate) {
            case .running: { application.terminate(nil) }
            case .waitingForServices: { application.reply(toApplicationShouldTerminate: true) }
            case .readyToTerminate: nil
            }
        complete?()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public struct AppLifecycle {
    @MemberwiseInit(.public) public struct LoggingConfiguration: Equatable, Sendable {
        public var file: RotatingFile.Policy = .init()
        public var terminalLogLevel: Logger.Level = .warning
        public var diagnosticLogLevel: Logger.Level = .warning
        public var diagnosticThrottleCapacity = 1024
        public var errorMaximumCauseDepth = 2
        public var processMetrics: ProcessMetricsDetail = .basic
    }

    public enum Observability: Sendable {
        case process(identity: AppIdentity = .current, logging: LoggingConfiguration = .init(), watchdog: MainThreadWatchdog.Configuration? = .init())
        case inherited
    }

    private static var processObservabilityInstalled = false

    public let scopes: [Any.Type]
    public var loginItems: @MainActor ([LaunchdService]) throws(any Error) -> [LaunchdService] = { _ in [] }
    public var observability: Observability = .process()
    public var updates: SoftwareUpdate? = .automatic
    public var disclaimsResponsibility = false
    public var shutdownSignals: [UnixSignal] = [.sigterm, .sigint]
    public var shutdownLimit: Duration?
    public var prepare: @MainActor (NSApplication) -> Void = { _ in }
    private let services: @MainActor () throws(any Error) -> [any Service]

    public init(scopes: [Any.Type], services: @escaping @MainActor () throws(any Error) -> [any Service]) { (self.scopes, self.services) = (scopes, services) }

    private var logger: Logger { Logger(label: String(reflecting: scopes.first ?? Self.self)) }

    // --- [RUNNING]

    public func main() -> Never {
        switch Result(catching: disclaim) {
        case .failure(let error):
            _ = Result { () throws(any Error) in try FileDescriptor.standardError.writeAll(Data("\(error)\n".utf8)) }
            exit(EXIT_FAILURE)
        case .success:
            let app = NSApplication.shared
            let delegate = Delegate(preparing: prepare) { delegate in
                switch await Result(catching: { () async throws(HostingError) in try await host(quitting: delegate.quitting) }) {
                case .success: delegate.finish(in: app)
                case .failure(let failure):
                    logger.critical("Application service failed", error: failure)
                    exit(EXIT_FAILURE)
                }
            }
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
            exit(EXIT_SUCCESS)
        }
    }

    public func run() async throws(HostingError) {
        try disclaim()
        try await host(quitting: nil)
    }

    private func disclaim() throws(HostingError) {
        switch disclaimsResponsibility {
        case true: try HostingError.catching { try ProcessInstance.disclaimResponsibility() }
        case false: ()
        }
    }

    private func host(quitting: AsyncStream<Void>?) async throws(HostingError) {
        let installed = try Self.installTelemetry(observability: observability, scopes: scopes)
        let logger = logger
        let declared = try LaunchdService.declared()
        let registration = try HostingError.catching { try loginItems(declared) }
        let application = try HostingError.catching { try services() }
        let installation = ClosureService { try await Self.register(registration, to: logger) }
        let (companions, background, primary): ([any Service], [any Service], [any Service]) =
            switch application.isEmpty {
            case true: ([], [], [installation])
            case false:
                (
                    (installed.map { installed in [MetricKitReports(to: logger), Self.diagnostics(to: logger, watchdog: installed.watchdog)] } ?? []) + [updates].compactMap(\.self), [installation],
                    application
                )
            }
        let stop = quitting.map { notifications in ClosureService { _ = await notifications.cancelOnGracefulShutdown().first { _ in true } } }
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = ([installed?.telemetry].compactMap(\.self) + companions).map { service in .init(service: service) }
        let ignored: [ServiceGroupConfiguration.ServiceConfiguration] = background.map { service in .init(service: service, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore) }
        let managed: [ServiceGroupConfiguration.ServiceConfiguration] = (primary + [stop].compactMap(\.self)).map { service in
            .init(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        var configuration = ServiceGroupConfiguration(services: held + ignored + managed, gracefulShutdownSignals: shutdownSignals, logger: logger)
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
        let ownLimits = declared.filter { service in service.starts(executable) }.compactMap { service in service.declaration?.plist.exitTimeout }
        configuration.maximumGracefulShutdownDuration = (ownLimits + [shutdownLimit].compactMap(\.self)).min()
        let context: InstrumentationContext =
            InstrumentationContext.current
            ?? {
                var extracted = InstrumentationContext.topLevel
                InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &extracted, using: EnvironmentCarrier())
                return extracted
            }()
        try await HostingError.catching { try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() } }
    }

    private static func installTelemetry(observability: Observability, scopes: [Any.Type]) throws(HostingError) -> (telemetry: any Service, watchdog: MainThreadWatchdog.Configuration?)? {
        switch observability {
        case .process where processObservabilityInstalled: throw HostingError.observabilityInstalled
        case .process(let identity, let logging, let watchdog):
            processObservabilityInstalled = true
            let telemetry = Telemetry.bootstrap(scopes: scopes, identity: identity, logging: logging)
            return (telemetry, watchdog)
        case .inherited: return nil
        }
    }

    private static func register(_ services: [LaunchdService], to logger: Logger) async throws(HostingError) {
        let result = await services.concurrentMap { service in await Result { () async throws(HostingError) in try await service.register() } }
        let approvals = result.count { outcome in outcome[case: \.success] == .requestedApproval }
        let notifyApproval: (() -> Void)? =
            approvals > 0
            ? {
                LaunchdService.openSettings()
                logger.notice("Login item approval required", metadata: ["registrations": .stringConvertible(approvals)])
            } : nil
        notifyApproval?()
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
        let startsAtLogin = services.contains { service in service.starts(executable) && service.status == .enabled }
        let relaunched: NSApplication? = startsAtLogin ? NSApp : nil
        relaunched?.disableRelaunchOnLogin()
        let failures = result.compactMap { outcome in outcome[case: \.failure] }
        failures.forEach { logger.error("Launchd service registration failed", error: $0) }
        _ = try result.mapCollectingErrors { outcome throws(HostingError) in try outcome.get() }
    }

    private static func diagnostics(to logger: Logger, watchdog configuration: MainThreadWatchdog.Configuration?) -> ClosureService {
        let watchdog = configuration.map(MainThreadWatchdog.init)
        return ClosureService {
            logCrashReports(to: logger)
            await watchdog?.stalls().cancelOnGracefulShutdown().forEach { stall in
                let (message, stack): (Logger.Message, Logger.MetadataValue?) =
                    switch stall.phase {
                    case .blocked(let frames): ("Main thread stalled", "\(frames.map(\.description).joined(separator: "\n"), privacy: .public)")
                    case .ended: ("Main thread recovered", nil)
                    }
                let metadata: Logger.Metadata = [
                    "duration": "\(stall.duration, privacy: .public)", "threshold": configuration.map { limits in "\(limits.threshold, privacy: .public)" }, OTelAttribute.code.stacktrace: stack
                ].compactMapValues(\.self)
                logger.warning(message, metadata: metadata)
            }
            try await gracefulShutdown()
        }
    }

    private nonisolated static func logCrashReports(to logger: Logger) {
        let defaults = UserDefaults.standard
        let scan = CrashReportMonitor().scan(since: defaults.object(forKey: CrashReportMonitor.sinceKey) as? Date)
        scan.failures.forEach { logger.warning("Crash report read failed", error: $0) }
        scan.reports.forEach { entry in
            switch entry.json {
            case .success(let json): logger.critical("Previous crash report", metadata: ["file": "\(entry.report.url.lastPathComponent, privacy: .public)", "report": "\(json, privacy: .private)"])
            case .failure(let error): logger.warning("Crash report encode failed", error: error)
            }
        }
        defaults.set(scan.scannedAt, forKey: CrashReportMonitor.sinceKey)
    }
}
