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

        package func startupLogger(label: String) -> Logger {
            switch self {
            case .process(let identity, let logging, _):
                let (records, _) = Telemetry.makeRecordFactory(identity: identity, filter: LogFilter(roots: []), consoleLevel: .critical, logging: logging)
                return Logger(label: label) { name in records(name, nil, nil) }
            case .inherited: return Logger(label: label)
            }
        }
    }

    private static var processObservabilityInstalled = false

    public let scopes: [Any.Type]
    public var loginItems: (@MainActor ([LaunchdService]) throws(any Error) -> [LaunchdService])? = { _ in [] }
    public var observability: Observability = .process()
    public var updates: SoftwareUpdate? = .automatic
    public var disclaimsResponsibility = false
    public var shutdownSignals: [UnixSignal] = [.sigterm, .sigint]
    public var shutdownLimit: Duration?
    public var prepare: @MainActor (NSApplication) -> Void = { _ in }
    private let services: @MainActor () throws(any Error) -> [any Service]

    public init(scopes: [Any.Type], services: @escaping @MainActor () throws(any Error) -> [any Service]) { (self.scopes, self.services) = (scopes, services) }

    private var scope: String { String(reflecting: scopes.first ?? Self.self) }

    // --- [RUNNING]

    public func main() -> Never {
        do throws(HostingError) { try disclaim() } catch {
            observability.startupLogger(label: scope).critical("Application startup failed", error: error)
            exit(EXIT_FAILURE)
        }
        let app = NSApplication.shared
        let delegate = Delegate(preparing: prepare) { delegate in
            do throws(HostingError) {
                try await host(quitting: delegate.quitting)
                delegate.finish(in: app)
            } catch {
                Logger(label: scope).critical("Application service failed", error: error)
                exit(EXIT_FAILURE)
            }
        }
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        exit(EXIT_SUCCESS)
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
        let logger = Logger(label: scope)
        let declared = try loginItems == nil ? [] : LaunchdService.declared()
        let registration = try HostingError.catching { try loginItems?(declared) ?? [] }
        let application = try HostingError.catching { try services() }
        func companions() -> [any Service] {
            let diagnostics: [any Service] = installed.map { [$0.telemetry.reloader, MetricKitReports(to: logger), Self.diagnostics(to: logger, watchdog: $0.watchdog)] } ?? []
            let installation =
                registration.isEmpty
                ? nil
                : ClosureService {
                    do throws(HostingError) { try await Self.register(registration, to: logger) } catch { logger.error("Launchd service registration failed", error: error) }
                    try await gracefulShutdown()
                }
            let background: [(any Service)?] = [updates, installation]
            return diagnostics + background.compactMap(\.self)
        }
        let (background, primary): ([any Service], [any Service]) = application.isEmpty ? ([], [ClosureService { try await Self.register(registration, to: logger) }]) : (companions(), application)
        let stop = quitting.map { notifications in ClosureService { _ = await notifications.cancelOnGracefulShutdown().first { _ in true } } }
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = ((installed?.telemetry.services ?? []) + background).map { service in .init(service: service) }
        let managed: [ServiceGroupConfiguration.ServiceConfiguration] = (primary + [stop].compactMap(\.self)).map { service in
            .init(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        var configuration = ServiceGroupConfiguration(services: held + managed, gracefulShutdownSignals: shutdownSignals, logger: logger)
        configuration.maximumGracefulShutdownDuration = (declared.map(\.shutdownLimit) + [shutdownLimit]).compactMap(\.self).min()
        let context: InstrumentationContext =
            InstrumentationContext.current
            ?? {
                var extracted = InstrumentationContext.topLevel
                InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &extracted, using: EnvironmentCarrier())
                return extracted
            }()
        try await HostingError.catching { try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() } }
    }

    private static func installTelemetry(observability: Observability, scopes: [Any.Type]) throws(HostingError) -> (telemetry: Telemetry, watchdog: MainThreadWatchdog.Configuration?)? {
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
        switch approvals {
        case 0: break
        default:
            LaunchdService.openSettings()
            logger.notice("Login item approval required", metadata: ["registrations": .stringConvertible(approvals)])
        }
        let startsAtLogin = zip(services, result).contains { service, outcome in
            switch outcome {
            case .success(.registered), .success(.unchanged): service.startsCurrentProcess
            case .success(.requestedApproval), .success(.awaitingApproval), .failure: false
            }
        }
        (startsAtLogin ? NSApp : nil)?.disableRelaunchOnLogin()
        switch HostingError(result.map { $0[case: \.failure] }) {
        case let failure?: throw failure
        case nil: break
        }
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
