public import AppKit
internal import CasePathsCore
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

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public struct AppLifecycle {
    @MemberwiseInit(.public) public struct LoggingConfiguration: Equatable, Sendable {
        public var file: RotatingFile.Policy = .init()
        public var terminalLogLevel: Logger.Level = .warning
        public var diagnosticLogLevel: Logger.Level = .warning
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
            case starting
            case running(ServiceGroup)
            case waitingForServices
            case readyToTerminate
        }

        private var state = State.starting
        private var prepare: (@MainActor () -> Void)?
        private var launch: (@MainActor (Delegate) async -> Void)?
        private let prepared = Deferred<Void, Never>()
        private let reopen: @MainActor (NSApplication, Bool) -> Bool

        init(preparing prepare: @escaping @MainActor () -> Void, reopen: @escaping @MainActor (NSApplication, Bool) -> Bool = { _, _ in true }, launch: @escaping @MainActor (Delegate) async -> Void) {
            (self.prepare, self.reopen, self.launch) = (prepare, reopen, launch)
        }

        fileprivate var isStarting: Bool { if case .starting = state { true } else { false } }

        func applicationWillFinishLaunching(_: Notification) {
            prepare.take()?()
            prepared.resolve()
        }

        func applicationDidFinishLaunching(_: Notification) {
            Task {
                _ = await prepared.outcome()
                let pending = launch.take()
                await pending?(self)
            }
        }

        func attach(_ group: ServiceGroup) -> Bool {
            let isExpected = isStarting
            state = isExpected ? .running(group) : state
            return isExpected
        }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { shouldHandleReopen { reopen(sender, hasVisibleWindows) } }

        func shouldHandleReopen(_ decide: () -> Bool) -> Bool {
            switch state {
            case .starting, .running: decide()
            case .waitingForServices, .readyToTerminate: false
            }
        }

        func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply { shouldTerminate() }

        func shouldTerminate() -> NSApplication.TerminateReply {
            switch state {
            case .starting, .readyToTerminate:
                prepare = nil
                launch = nil
                prepared.resolve()
                state = .readyToTerminate
                return .terminateNow
            case .running(let group):
                state = .waitingForServices
                Task { await group.triggerGracefulShutdown() }
                return .terminateLater
            case .waitingForServices: return .terminateLater
            }
        }

        func finish(terminate: () -> Void, reply: () -> Void) {
            switch exchange(&state, with: .readyToTerminate) {
            case .running: terminate()
            case .waitingForServices: reply()
            case .starting, .readyToTerminate: ()
            }
        }
    }

    struct Operations: Sendable {
        var discover: @Sendable () throws(HostingError) -> [LaunchdService] = LaunchdService.declared
        var register: @Sendable (LaunchdService) async throws(HostingError) -> LaunchdService.Registration = { service async throws(HostingError) in try await service.register() }
    }

    private static var processObservabilityInstalled = false

    public let scopes: [Any.Type]
    public var loginItems: (@MainActor ([LaunchdService]) throws(any Error) -> [LaunchdService])? = { _ in [] }
    public var observability: Observability
    public var updates: SoftwareUpdate? = .automatic
    public var disclaimsResponsibility = false
    public var shutdownSignals: [UnixSignal] = [.sigterm, .sigint]
    public var shutdownLimit: Duration?
    public var prepare: @MainActor (NSApplication) -> Void = { _ in }
    public var reopen: @MainActor (NSApplication, Bool) -> Bool = { _, _ in true }
    var operations = Operations()
    private let services: @MainActor () throws(any Error) -> [any Service]

    public init(scopes: [Any.Type], observability: Observability = .process(), services: @escaping @MainActor () throws(any Error) -> [any Service]) {
        (self.scopes, self.observability, self.services) = (scopes, observability, services)
    }

    private var scope: String { String(reflecting: scopes.first ?? Self.self) }

    // --- [EXECUTION]

    public func main() -> Never {
        do throws(HostingError) { try disclaim() } catch {
            observability.startupLogger(label: scope).critical("Application startup failed", error: error)
            exit(EXIT_FAILURE)
        }
        let app = NSApplication.shared
        let delegate = Delegate(
            preparing: { prepare(app) }, reopen: reopen,
            launch: { delegate in
                do throws(HostingError) {
                    try await host(delegate: delegate)
                    delegate.finish(terminate: { app.terminate(nil) }, reply: { app.reply(toApplicationShouldTerminate: true) })
                } catch {
                    Logger(label: scope).critical("Application service failed", error: error)
                    exit(EXIT_FAILURE)
                }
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
        switch Result(catching: { () throws(HostingError) in try assemble(for: delegate) }) {
        case .success(let (group, context)) where delegate?.attach(group) != false: try await HostingError.catching { try await InstrumentationContext.withValue(context) { try await group.run() } }
        case .failure(let error) where delegate?.isStarting != false: throw error
        case .success, .failure: ()
        }
    }

    private func disclaim() throws(HostingError) { try HostingError.catching(disclaimsResponsibility ? ProcessInstance.disclaimResponsibility : {}) }

    // --- [ASSEMBLY]

    func configuration(companions: [any Service], primary: [any Service], declared: [LaunchdService], logger: Logger) -> ServiceGroupConfiguration {
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = companions.map { .init(service: $0) }
        let managed: [ServiceGroupConfiguration.ServiceConfiguration] = primary.map { service in
            .init(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        var configuration = ServiceGroupConfiguration(services: held + managed, gracefulShutdownSignals: shutdownSignals, logger: logger)
        configuration.maximumGracefulShutdownDuration = (declared.map(\.shutdownLimit) + [shutdownLimit]).lazy.compactMap(\.self).filter { $0 > .zero }.min()
        return configuration
    }

    private func assemble(for delegate: Delegate?) throws(HostingError) -> (group: ServiceGroup, context: InstrumentationContext) {
        func expecting<Value>(_ step: () throws(any Error) -> Value) throws(HostingError) -> Value {
            try HostingError.require(delegate?.isStarting != false, .cancelled)
            return try HostingError.catching(step)
        }
        let installed = try expecting { try Self.installTelemetry(observability: observability, scopes: scopes) }
        let logger = Logger(label: scope)
        let declared = try expecting { try loginItems == nil ? [] : operations.discover() }
        let registration = try expecting { try loginItems?(declared) ?? [] }
        let application = try expecting { try services() }
        let install: @Sendable () async throws(HostingError) -> Void = { () async throws(HostingError) in try await register(registration, to: logger) }
        let registrar = ClosureService {
            do throws(HostingError) { try await install() } catch { logger.error("Launchd service registration failed", error: error) }
            try await gracefulShutdown()
        }
        let diagnostics: [any Service] = installed.map { [$0.telemetry.reloader, MetricKitReports(to: logger), Self.diagnostics(to: logger, watchdog: $0.watchdog, directories: $0.directories)] } ?? []
        let optional: [(any Service)?] = [updates, registration.isEmpty ? nil : registrar]
        let companions = (installed?.telemetry.services ?? []) + (application.isEmpty ? [] : diagnostics + optional.compactMap(\.self))
        let primary: [any Service] = application.isEmpty ? [ClosureService(install)] : application
        let group = ServiceGroup(configuration: configuration(companions: companions, primary: primary, declared: declared, logger: logger))
        return (group, InstrumentationContext.current ?? Self.launchContext())
    }

    private func register(_ services: [LaunchdService], to logger: Logger) async throws(HostingError) {
        let results = await services.concurrentMap { [register = operations.register] service in await Result { () async throws(HostingError) in try await register(service) } }
        switch results.count(where: { $0[case: \.success] == .requestedApproval }) {
        case 0: ()
        case let approvals:
            LaunchdService.openSettings()
            logger.notice("Login item approval required", metadata: ["registrations": .stringConvertible(approvals)])
        }
        switch zip(services, results).first(where: { service, outcome in service.startsCurrentProcess && [.registered, .unchanged].contains(outcome[case: \.success]) }) {
        case .some: NSApp?.disableRelaunchOnLogin()
        case nil: ()
        }
        try HostingError(results.map { $0[case: \.failure] })?.raise()
    }

    private static func launchContext() -> InstrumentationContext {
        var extracted = InstrumentationContext.topLevel
        InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &extracted, using: EnvironmentCarrier())
        return extracted
    }

    private static func installTelemetry(
        observability: Observability, scopes: [Any.Type]
    ) throws(HostingError) -> (telemetry: Telemetry, watchdog: MainThreadWatchdog.Configuration?, directories: [URL]?)? {
        switch observability {
        case .process where processObservabilityInstalled: throw HostingError.observabilityInstalled
        case .process(let identity, let logging, let watchdog):
            processObservabilityInstalled = true
            let telemetry = Telemetry.bootstrap(scopes: scopes, identity: identity, logging: logging)
            return (telemetry, watchdog, logging.crashReportDirectories)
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
