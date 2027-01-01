public import AppKit
internal import Concurrency
internal import Encoding
public import Files
public import Foundation
internal import Instrumentation
public import Logging
internal import MemberwiseInit
internal import OTelSemanticConventions
public import Processes
public import ServiceLifecycle
public import UnixSignals

public import class MetricKit.MetricManager

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public struct AppLifecycle {
    @MemberwiseInit(.public) public struct LoggingConfiguration: Equatable, Sendable {
        public var file: RotatingFile.Policy = .init()
        public var terminalLogLevel: Logging.Logger.Level = .warning
        public var diagnosticLogLevel: Logging.Logger.Level = .warning
        public var diagnosticThrottleCapacity = 1024
        public var records: JSONLogHandler.Configuration = .init()
        public var processMetrics: ProcessMetricsDetail = .basic
        public var signpostCacheCapacity = 128
        public var crashReportDirectories: [URL]? = CrashReport.directories
    }

    public enum Observability: Sendable {
        case process(identity: AppIdentity = .current, logging: LoggingConfiguration = .init(), watchdog: MainThreadWatchdog.Configuration? = .init())
        case inherited

        fileprivate func startupLogger(label: String) -> Logger {
            switch self {
            case .process(let identity, let logging, _):
                let (records, _) = Telemetry.makeRecordFactory(identity: identity, filter: LogFilter(roots: []), consoleLevel: .critical, logging: logging)
                return Logger(label: label) { name in records(name, nil, nil) }
            case .inherited: return Logger(label: label)
            }
        }
    }

    @MainActor final class Delegate: NSObject, NSApplicationDelegate {
        private enum State {
            enum LaunchEvent {
                case requested
                case prepared
            }

            case starting(LaunchEvent?, @MainActor (Delegate) async -> Void)
            case launching
            case running(ServiceGroup)
            case waitingForServices
            case readyToTerminate
        }

        private var state: State
        private var prepare: (@MainActor () -> Void)?
        private let reopen: @MainActor (NSApplication, Bool) -> Bool

        init(preparing prepare: @escaping @MainActor () -> Void, reopen: @escaping @MainActor (NSApplication, Bool) -> Bool = { _, _ in true }, launch: @escaping @MainActor (Delegate) async -> Void) {
            (self.prepare, self.reopen, state) = (prepare, reopen, .starting(nil, launch))
        }

        fileprivate var isStarting: Bool {
            switch state {
            case .starting, .launching: true
            default: false
            }
        }

        fileprivate var acceptsRequests: Bool {
            switch state {
            case .starting, .launching, .running: true
            case .waitingForServices, .readyToTerminate: false
            }
        }

        func applicationWillFinishLaunching(_: Notification) {
            switch prepare.take() {
            case let prepare? where isStarting:
                prepare()
                advance(.prepared)
            default: ()
            }
        }

        func applicationDidFinishLaunching(_: Notification) { advance(.requested) }

        private func advance(_ event: State.LaunchEvent) {
            switch state {
            case .starting(nil, let launch): state = .starting(event, launch)
            case .starting(let previous?, let launch) where previous != event:
                state = .launching
                Task.immediate { await launch(self) }
            default: ()
            }
        }

        func attach(_ group: ServiceGroup) -> Bool {
            let isExpected = isStarting
            state = isExpected ? .running(group) : state
            return isExpected
        }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { shouldHandleReopen { reopen(sender, hasVisibleWindows) } }

        func shouldHandleReopen(_ decide: () -> Bool) -> Bool { acceptsRequests && decide() }

        func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply { shouldTerminate() }

        func shouldTerminate() -> NSApplication.TerminateReply {
            switch state {
            case .starting, .launching:
                prepare = nil
                state = .readyToTerminate
                return .terminateNow
            case .running(let group):
                state = .waitingForServices
                Task.immediate { await group.triggerGracefulShutdown() }
                return .terminateLater
            case .waitingForServices: return .terminateLater
            case .readyToTerminate: return .terminateNow
            }
        }

        func finish(terminate: () -> Void, reply: () -> Void) {
            switch exchange(&state, with: .readyToTerminate) {
            case .running: terminate()
            case .waitingForServices: reply()
            case .starting, .launching, .readyToTerminate: ()
            }
        }
    }

    struct Operations: Sendable {
        var discover: @Sendable () async throws(HostingError) -> [LaunchdService] = { () async throws(HostingError) in
            try await withTaskExecutorPreference(LaunchdService.calls, isolation: nil) { @Sendable () throws(HostingError) in try LaunchdService.declared() }
        }
        var register: @Sendable (LaunchdService) async throws(HostingError) -> LaunchdService.Registration = { service async throws(HostingError) in try await service.register() }
    }

    private static var processObservabilityInstalled = false

    public let scopes: [Any.Type]
    public var loginItems: (@MainActor ([LaunchdService]) throws(any Error) -> [LaunchdService])? = { _ in [] }
    public var registrationResults: @MainActor ([(service: LaunchdService, result: Result<LaunchdService.Registration, HostingError>)]) -> Void = { results in
        switch results.count(where: { $0.result.success == .requestedApproval }) {
        case 0: ()
        case let approvals:
            LaunchdService.openSettings()
            Logger.current.notice("Login item approval required", metadata: ["registrations": .stringConvertible(approvals)])
        }
    }
    public var observability: Observability
    public var metricManager: MetricManager?
    public var updates: SoftwareUpdate? = .automatic
    public var disclaimsResponsibility = false
    public var shutdownSignals: [UnixSignal] = [.sigterm, .sigint]
    public var cancellationSignals: [UnixSignal] = []
    public var shutdownLimit: Duration?
    public var cancellationLimit: Duration?
    public var prepare: @MainActor (NSApplication) -> Void = { _ in }
    public var reopen: @MainActor (NSApplication, Bool) -> Bool = { _, _ in true }
    var operations = Operations()
    private let services: @MainActor () throws(any Error) -> [any Service]

    public init(scopes: [Any.Type], observability: Observability = .process(), services: @escaping @MainActor () throws(any Error) -> [any Service]) {
        (self.scopes, self.observability, self.services) = (scopes, observability, services)
    }

    private var scope: String { String(reflecting: scopes.first ?? Self.self) }

    // --- [EXECUTION] -----------------------------------------------------------------------

    public func main() -> Never {
        do throws(HostingError) { try disclaim() } catch {
            observability.startupLogger(label: scope).critical("Application startup failed", error: error)
            exit(EXIT_FAILURE)
        }
        let app = NSApplication.shared
        let delegate = Delegate(
            preparing: { prepare(app) }, reopen: reopen,
            launch: { delegate in
                do throws(HostingError) { try await host(delegate: delegate) } catch where delegate.acceptsRequests {
                    Logger(label: scope).critical("Application service failed", error: error)
                    exit(EXIT_FAILURE)
                } catch { Logger(label: scope).error("Application shutdown failed", error: error) }
                delegate.finish(terminate: { app.terminate(nil) }, reply: { app.reply(toApplicationShouldTerminate: true) })
            })
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        exit(EXIT_SUCCESS)
    }

    public func run() async throws(HostingError) {
        try disclaim()
        try await host(delegate: nil)
    }

    func host(delegate: Delegate?) async throws(HostingError) {
        do throws(HostingError) {
            try requireStartup(delegate)
            let installed = try installTelemetry()
            let logger = installed == nil ? Logger.current : Logger(label: scope)
            let context = InstrumentationContext.current ?? Self.launchContext()
            try await HostingError.catching { try await withLogger(logger) { _ in try await InstrumentationContext.withValue(context) { try await runServices(for: delegate, installed: installed) } } }
        } catch .cancelled where delegate?.acceptsRequests == false {}
    }

    private func requireStartup(_ delegate: Delegate?) throws(HostingError) { try HostingError.require(!Task.isCancelled && delegate?.isStarting != false, .cancelled) }

    private func disclaim() throws(HostingError) { try HostingError.catching(disclaimsResponsibility ? ProcessInstance.disclaimResponsibility : {}) }

    // --- [ASSEMBLY] ------------------------------------------------------------------------

    func configuration(companions: [any Service], primary: [any Service], declared: [LaunchdService], logger: Logger) -> ServiceGroupConfiguration {
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = companions.map { .init(service: $0) }
        let managed: [ServiceGroupConfiguration.ServiceConfiguration] = primary.map { service in
            .init(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        let graceful = shutdownSignals.filter { !cancellationSignals.contains($0) }
        var configuration = ServiceGroupConfiguration(services: held + managed, gracefulShutdownSignals: graceful, cancellationSignals: cancellationSignals, logger: logger)
        let limits: [Duration?] = declared.map(\.shutdownLimit) + [shutdownLimit]
        let durations: [Duration] = limits.compactMap(\.self)
        configuration.maximumGracefulShutdownDuration = durations.lazy.filter { $0 > Duration.zero }.min()
        configuration.maximumCancellationDuration = cancellationLimit.flatMap { $0 > .zero ? $0 : nil }
        return configuration
    }

    private func runServices(for delegate: Delegate?, installed: Telemetry?) async throws(any Error) {
        let declared = loginItems == nil ? [] : try await operations.discover()
        try requireStartup(delegate)
        let registration = try loginItems?(declared) ?? []
        try requireStartup(delegate)
        let application = try services()
        let logger = Logger.current
        let telemetry = installed?.services ?? []
        let plan: ServiceGroupConfiguration
        switch application.first {
        case nil: plan = configuration(companions: telemetry, primary: [ClosureService { try await register(registration) }], declared: declared, logger: logger)
        case .some:
            let diagnostics: [(any Service)?] =
                switch observability {
                case .process(_, let logging, let watchdog):
                    [installed?.reloader, MetricKitReports(to: logger, manager: metricManager), Self.diagnostics(to: logger, watchdog: watchdog, directories: logging.crashReportDirectories)]
                case .inherited: []
                }
            let registrar =
                registration.isEmpty
                ? nil
                : ClosureService {
                    do throws(HostingError) { try await register(registration) } catch { Logger.current.error("Launchd service registration failed", error: error) }
                    try await gracefulShutdown()
                }
            let companions: [(any Service)?] = diagnostics + [updates, registrar]
            plan = configuration(companions: telemetry + companions.compactMap(\.self), primary: application, declared: declared, logger: logger)
        }
        let group = ServiceGroup(configuration: plan)
        let running = delegate?.attach(group) == false ? nil : group
        try await running?.run()
    }

    private func register(_ services: [LaunchdService]) async throws(HostingError) {
        let results = await services.concurrentMap { [register = operations.register] service in
            (service: service, result: await Result { () async throws(HostingError) in try await register(service) })
        }
        registrationResults(results)
        let launchedAtLogin = results.contains { entry in
            switch entry.result {
            case .success(.registered), .success(.unchanged): entry.service.startsCurrentProcess
            default: false
            }
        }
        (launchedAtLogin ? NSApp : nil)?.disableRelaunchOnLogin()
        try HostingError(results.map { $0.result.failure })?.raise()
    }

    private static func launchContext() -> InstrumentationContext {
        var extracted = InstrumentationContext.topLevel
        InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &extracted, using: EnvironmentCarrier())
        return extracted
    }

    private func installTelemetry() throws(HostingError) -> Telemetry? {
        switch observability {
        case .process where Self.processObservabilityInstalled: throw HostingError.observabilityInstalled
        case .process(let identity, let logging, _):
            Self.processObservabilityInstalled = true
            return Telemetry.bootstrap(scopes: scopes, identity: identity, logging: logging)
        case .inherited: return nil
        }
    }

    private static func diagnostics(to logger: Logger, watchdog configuration: MainThreadWatchdog.Configuration?, directories: [URL]?) -> ClosureService {
        let watchdog = configuration.map(MainThreadWatchdog.init)
        let crashes = directories.map { CrashReportMonitor(directories: $0) }
        return ClosureService {
            crashes?.log(to: logger, now: .now)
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
}
