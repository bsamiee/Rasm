public import AppKit
public import Applications
internal import AsyncAlgorithms
private import CloudKit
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

// --- [TYPES] ---------------------------------------------------------------------------

struct CrashReportMonitor: Sendable {
    private struct Cursor: Codable {
        let since: Date
        let reported: [URL: Date]
    }

    var directories = CrashReport.directories
    var sinceKey = AppLifecycle.LoggingConfiguration().crashReportCursor
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)

    func scan(
        since earliest: Date?, now: Date, bundle: Bundle = .main, reported: [URL: Date] = [:]
    ) -> (reports: [(report: CrashReport, json: Result<String, HostingError>)], failures: [FileError], scannedAt: Date, reported: [URL: Date]) {
        let found: (reports: [CrashReport], failures: [FileError]) =
            switch earliest {
            case let start? where start < now: CrashReport.reports(since: start, before: now, in: directories) { report in report.kind == .crash && report.isWritten(by: bundle) }
            case .some, nil: ([], [])
            }
        let encoded = found.reports.filter { report in reported[report.url] != report.date }.map { report in
            (report: report, json: Result { () throws(HostingError) in try HostingError.catching(at: report.url) { String(decoding: try encoder.encode(report), as: UTF8.self) } })
        }
        let emitted = encoded.compactMap { entry in entry.json.success.map { _ in (entry.report.url, entry.report.date) } }
        let complete = found.failures.isEmpty && emitted.count == encoded.count
        return (encoded, found.failures, complete ? now : earliest ?? now, complete ? [:] : reported.merging(emitted) { _, latest in latest })
    }

    func log(to logger: Logger, now: Date, bundle: Bundle = .main, identity: AppIdentity) {
        let previous = Result { () throws(HostingError) in try identity.read(Cursor.self, from: sinceKey) }
        switch previous {
        case .failure(let error): logger.warning("Could not read the last crash report date", error: error)
        case .success(let cursor):
            let scan = scan(since: cursor?.since, now: now, bundle: bundle, reported: cursor?.reported ?? [:])
            scan.failures.forEach { logger.warning("Crash report read failed", error: $0) }
            scan.reports.forEach { entry in
                switch entry.json {
                case .success(let json): logger.critical("Previous crash report", metadata: ["file": "\(entry.report.url.lastPathComponent, privacy: .public)", "report": "\(json, privacy: .private)"])
                case .failure(let error): logger.warning("Crash report encode failed", error: error)
                }
            }
            do { try identity.save(Cursor(since: scan.scannedAt, reported: scan.reported), to: sinceKey) } catch { logger.warning("Could not save the last crash report read", error: error) }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public struct AppLifecycle {
    @MemberwiseInit(.public) public struct LoggingConfiguration: Equatable, Sendable {
        public var file: RotatingFile.Policy = .init()
        public var terminalLogLevel: Logging.Logger.Level = .warning
        public var diagnosticLogLevel: Logging.Logger.Level = .warning
        public var diagnosticThrottleCapacity = 1024
        public var records: JSONLogHandler.Configuration = .init()
        public var processMetrics: ProcessMetricsDetail = .basic
        public var hostIdentityTimeout: Duration = .nanoseconds(1)
        public var signpostCacheCapacity = 128
        public var crashReportCursor = "crashReports.since"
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

    public enum Ending: Sendable {
        case reopen
        case unregister
    }

    @MainActor final class Delegate: NSObject, NSApplicationDelegate {
        private enum State {
            case starting(prepare: (@MainActor () -> Void)?, requested: Bool, launch: @MainActor (Delegate) async -> Void)
            case prepared(@MainActor (Delegate) async -> Void)
            case launching(Task<Void, Never>)
            case running(ServiceGroup)
            case waitingForServices
            case readyToTerminate

            var accepts: (startup: Bool, requests: Bool) {
                switch self {
                case .starting, .prepared, .launching: (true, true)
                case .running: (false, true)
                case .waitingForServices, .readyToTerminate: (false, false)
                }
            }
        }

        private var state: State
        private(set) var ending: Ending?
        private let reopen: @MainActor (NSApplication, Bool) -> Bool
        private let open: @MainActor ([URL]) -> Void

        init(
            preparing prepare: @escaping @MainActor () -> Void, reopen: @escaping @MainActor (NSApplication, Bool) -> Bool = { _, _ in true }, open: @escaping @MainActor ([URL]) -> Void = { _ in },
            launch: @escaping @MainActor (Delegate) async -> Void
        ) {
            (self.reopen, self.open) = (reopen, open)
            state = .starting(prepare: prepare, requested: false, launch: launch)
        }

        fileprivate var isStarting: Bool { state.accepts.startup }
        fileprivate var acceptsRequests: Bool { state.accepts.requests }

        func applicationWillFinishLaunching(_: Notification) {
            let preparation: (@MainActor () -> Void)?
            (state, preparation) =
                switch state {
                case .starting(let work?, let requested, let launch): (.starting(prepare: nil, requested: requested, launch: launch), work)
                case .starting, .prepared, .launching, .running, .waitingForServices, .readyToTerminate: (state, nil)
                }
            preparation?()
            advance(prepared: preparation != nil)
        }

        func applicationDidFinishLaunching(_: Notification) { advance(requested: true) }

        private func advance(prepared: Bool = false, requested: Bool = false) {
            state =
                switch state {
                case .starting(_, true, let launch) where prepared, .prepared(let launch) where requested: .launching(Task { await launch(self) })
                case .starting(_, _, let launch) where prepared: .prepared(launch)
                case .starting(let prepare, _, let launch) where requested: .starting(prepare: prepare, requested: true, launch: launch)
                case .starting, .prepared, .launching, .running, .waitingForServices, .readyToTerminate: state
                }
        }

        func attach(_ group: ServiceGroup) -> Bool {
            let accepted = isStarting
            state = accepted ? .running(group) : state
            return accepted
        }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { shouldHandleReopen { reopen(sender, hasVisibleWindows) } }

        func shouldHandleReopen(_ decide: () -> Bool) -> Bool { acceptsRequests && decide() }

        func application(_: NSApplication, open urls: [URL]) { open(urls) }

        func terminate(_ app: NSApplication, then ending: Ending) {
            switch state {
            case .starting, .prepared, .launching, .running:
                self.ending = ending
                app.terminate(nil)
            case .waitingForServices, .readyToTerminate: return
            }
        }

        func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
            defer { AsyncScriptCommand.endSession() }
            return shouldTerminate()
        }

        func shouldTerminate() -> NSApplication.TerminateReply {
            switch state {
            case .starting, .prepared:
                state = .readyToTerminate
                return .terminateNow
            case .launching(let startup):
                state = .waitingForServices
                startup.cancel()
                return .terminateLater
            case .running(let group):
                state = .waitingForServices
                Task.immediate { await group.triggerGracefulShutdown() }
                return .terminateLater
            case .waitingForServices: return .terminateLater
            case .readyToTerminate: return .terminateNow
            }
        }

        func finish(terminate: @escaping () -> Void, reply: @escaping () -> Void) {
            let complete: (() -> Void)? =
                switch exchange(&state, with: .readyToTerminate) {
                case .running, .launching: terminate
                case .waitingForServices: reply
                case .starting, .prepared, .readyToTerminate: nil
                }
            complete?()
        }
    }

    struct Operations: Sendable {
        var discover: @Sendable () async throws(HostingError) -> [LaunchdService] = { () async throws(HostingError) in
            try await withTaskExecutorPreference(LaunchdService.calls, isolation: nil) { @Sendable () throws(HostingError) in try LaunchdService.declared() }
        }
        var register: @Sendable (LaunchdService) async throws(HostingError) -> LaunchdService.Registration = { service async throws(HostingError) in try await service.register(.enable) }
        var unregister: @Sendable (LaunchdService) async throws(HostingError) -> Void = { service async throws(HostingError) in try await service.unregister() }
    }

    private static var processObservabilityInstalled = false

    public let scopes: [Any.Type]
    public var loginItems: (@MainActor ([LaunchdService]) throws(any Error) -> [LaunchdService])? = { _ in [] }
    public var registered: (@MainActor @Sendable (LaunchdService, LaunchdService.Registration) -> Void)?
    public var registrationFailed: (@MainActor @Sendable (HostingError) -> Void)?
    public var observability: Observability
    public var metricManager: MetricManager?
    public var updates: SoftwareUpdate? = SoftwareUpdate(configuration: .automatic)
    public var offersInstallation = false
    public var installationDestination: InstallationSelection.Destination = .applications(.localDomainMask)
    public var installationLimit: Duration?
    public var presentInstallation: @MainActor (Result<InstallationSelection, ApplicationError>) -> NSApplication.ModalResponse = { result in
        let alert = NSAlert()
        switch result {
        case .success:
            alert.messageText = String(localized: "Install in Applications?", bundle: .module)
            alert.informativeText = String(localized: "Open the installed copy to use login items and background services. Your settings will stay with you.", bundle: .module)
            alert.addButton(withTitle: String(localized: "Install and Open", bundle: .module))
        case .failure:
            alert.messageText = String(localized: "The installed copy could not open.", bundle: .module)
            alert.informativeText = String(localized: "Quit any other copies, then open the app from Applications.", bundle: .module)
            alert.addButton(withTitle: String(localized: "Quit", bundle: .module))
        }
        alert.addButton(withTitle: String(localized: "Use This Copy", bundle: .module))
        return alert.runModal()
    }
    public var predecessorKey = "\(AppIdentity.bundle.identifier).predecessor"
    public var prepareProcess: (@MainActor () throws(any Error) -> Void)?
    public var shutdownSignals: [UnixSignal] = [.sigterm, .sigint]
    public var cancellationSignals: [UnixSignal] = []
    public var shutdownLimit: Duration?
    public var cancellationLimit: Duration?
    public var prepare: @MainActor (NSApplication) -> Void = { _ in }
    public var reopen: @MainActor (NSApplication, Bool) -> Bool = { _, _ in true }
    public var open: @MainActor ([URL]) -> Void = { _ in }
    var operations = Operations()
    private let services: @MainActor () throws(any Error) -> [any Service]

    public init(scopes: [Any.Type], observability: Observability = .process(), services: @escaping @MainActor () throws(any Error) -> [any Service]) {
        (self.scopes, self.observability, self.services) = (scopes, observability, services)
    }

    private var scope: String { String(reflecting: scopes.first ?? Self.self) }

    // --- [EXECUTION] -----------------------------------------------------------------------

    public func main() -> Never {
        do throws(HostingError) { _ = try HostingError.catching { try prepareProcess?() } } catch {
            observability.startupLogger(label: scope).critical("Application startup failed", error: error)
            exit(EXIT_FAILURE)
        }
        let app = NSApplication.shared
        let delegate = Delegate(
            preparing: { prepare(app) }, reopen: reopen, open: open,
            launch: { delegate in
                do throws(HostingError) {
                    let owner = await selectInstallation()
                    try await owner?.host(delegate: delegate)
                } catch where delegate.acceptsRequests {
                    Logger(label: scope).critical("Application service failed", error: error)
                    exit(EXIT_FAILURE)
                } catch { Logger(label: scope).error("Application shutdown failed", error: error) }
                AsyncScriptCommand.endSession()
                await withTaskCancellationShield { await complete(delegate.ending) }
                delegate.finish(terminate: { app.terminate(nil) }, reply: { app.reply(toApplicationShouldTerminate: true) })
            })
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        exit(EXIT_SUCCESS)
    }

    public static func terminate(then ending: Ending) { (NSApplication.shared.delegate as? Delegate)?.terminate(.shared, then: ending) }

    private func selectInstallation() async -> Self? {
        let predecessor = ProcessInfo.processInfo.environment[predecessorKey].flatMap(ProcessInstance.init(rawValue:))
        var temporary = self
        temporary.updates = nil
        temporary.loginItems = nil
        do throws(ApplicationError) {
            do throws(ApplicationError) { _ = try await ApplicationError.catching { try await predecessor?.waitForExit() } } catch {
                try ApplicationError.require(predecessor?.hasExited == true, error)
            }
            try ApplicationError.checkCancellation()
            let resolution = try await offersInstallation ? InstallationSelection.resolve(within: installationLimit) : nil
            switch resolution {
            case .opened?: return nil
            case .current?, nil: return self
            case .temporary(let selection)?:
                try ApplicationError.checkCancellation()
                let choice = presentInstallation(.success(selection))
                try ApplicationError.checkCancellation()
                switch choice {
                case .alertFirstButtonReturn:
                    try await handoff(to: selection.install(in: installationDestination))
                    return nil
                case .alertSecondButtonReturn: return temporary
                default: return nil
                }
            }
        } catch where Task.isCancelled { return nil } catch {
            observability.startupLogger(label: scope).error("The installed application could not be opened", error: error)
            return presentInstallation(.failure(error)) == .alertSecondButtonReturn ? temporary : nil
        }
    }

    private func handoff(to installed: Installation) async throws(ApplicationError) {
        let current = try ApplicationError.catching { try ProcessInstance.current() }
        _ = try await installed.open(within: installationLimit, stateRestoration: .system) { configuration in
            configuration.createsNewApplicationInstance = true
            configuration.environment[predecessorKey] = current.rawValue
        }
    }

    private func complete(_ ending: Ending?) async {
        do throws(HostingError) {
            switch ending {
            case .reopen?: try await HostingError.catching { try await handoff(to: Installation.read(at: Bundle.main.bundleURL)) }
            case .unregister?: try await forEach(operations.discover() + [.mainApp], operations.unregister)
            case nil: return
            }
        } catch { Logger(label: scope).error("Application ended without its last step", error: error, metadata: ["step": "\(ending.map(String.init(describing:)) ?? "", privacy: .public)"]) }
    }

    public func run() async throws(HostingError) {
        _ = try HostingError.catching { try prepareProcess?() }
        try await host(delegate: nil)
    }

    func host(delegate: Delegate?) async throws(HostingError) {
        do throws(HostingError) {
            try requireStartup(delegate)
            let installed = try installTelemetry()
            let logger = installed == nil ? Logger.current : Logger(label: scope)
            let context = InstrumentationContext.current ?? Self.launchContext()
            try await HostingError.catching { try await withLogger(logger) { _ in try await InstrumentationContext.withValue(context) { try await runServices(for: delegate, installed: installed) } } }
        } catch .cancelled where delegate?.acceptsRequests == false { return }
    }

    private func requireStartup(_ delegate: Delegate?) throws(HostingError) { try HostingError.require(!Task.isCancelled && delegate?.isStarting != false, .cancelled) }

    // --- [ASSEMBLY] ------------------------------------------------------------------------

    func configuration(companions: [any Service], primary: [any Service], declared: [LaunchdService], logger: Logger) -> ServiceGroupConfiguration {
        let held: [ServiceGroupConfiguration.ServiceConfiguration] = companions.map { .init(service: $0) }
        let managed: [ServiceGroupConfiguration.ServiceConfiguration] = primary.map { service in
            .init(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        let graceful = shutdownSignals.filter { !cancellationSignals.contains($0) }
        var configuration = ServiceGroupConfiguration(services: held + managed, gracefulShutdownSignals: graceful, cancellationSignals: cancellationSignals, logger: logger)
        configuration.maximumGracefulShutdownDuration = (declared.compactMap(\.shutdownLimit) + [shutdownLimit].compactMap(\.self)).filter { $0 > .zero }.min()
        configuration.maximumCancellationDuration = cancellationLimit.flatMap { $0 > .zero ? $0 : nil }
        return configuration
    }

    private func runServices(for delegate: Delegate?, installed: Telemetry?) async throws(any Error) {
        let declared = loginItems == nil ? [] : try await operations.discover()
        try requireStartup(delegate)
        let registration = try loginItems?(declared) ?? []
        let register: @Sendable (LaunchdService) async throws(HostingError) -> Void = { [operations, registered] service async throws(HostingError) in
            let result = try await operations.register(service)
            await registered?(service, result)
        }
        try requireStartup(delegate)
        let application = try services()
        let logger = Logger.current
        let telemetry = installed?.services ?? []
        let plan: ServiceGroupConfiguration
        switch application.first {
        case nil: plan = configuration(companions: telemetry, primary: [ClosureService { try await forEach(registration, register) }], declared: declared, logger: logger)
        case .some:
            let diagnostics: [(any Service)?] =
                switch observability {
                case .process(let identity, let logging, let watchdog):
                    [installed?.reloader, MetricKitReports(to: logger, manager: metricManager), Self.diagnostics(to: logger, identity: identity, watchdog: watchdog, logging: logging)]
                case .inherited: []
                }
            let launchers = delegate == nil ? [] : (declared + [.mainApp]).filter(\.startsCurrentProcess)
            let registrar = ClosureService {
                await launchers.async.forEach { service in await service.disableRelaunch() }
                do throws(HostingError) { try await forEach(registration, register) } catch {
                    Logger.current.error("Launchd service registration failed", error: error)
                    await registrationFailed?(error)
                }
                try await gracefulShutdown()
            }
            let companions: [(any Service)?] = diagnostics + [updates, registrar]
            plan = configuration(companions: telemetry + companions.compactMap(\.self), primary: application, declared: declared, logger: logger)
        }
        let group = ServiceGroup(configuration: plan)
        try HostingError.require(delegate?.attach(group) != false, .cancelled)
        try await group.run()
    }

    private func forEach(_ services: [LaunchdService], _ change: @escaping @Sendable (LaunchdService) async throws(HostingError) -> Void) async throws(HostingError) {
        let results = await services.concurrentMap { service in await Result { () async throws(HostingError) in try await change(service) } }
        try HostingError(results.map(\.failure))?.raise()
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

    private static func diagnostics(to logger: Logger, identity: AppIdentity, watchdog configuration: MainThreadWatchdog.Configuration?, logging: LoggingConfiguration) -> ClosureService {
        let watchdog = configuration.map(MainThreadWatchdog.init)
        let crashes = logging.crashReportDirectories.map { CrashReportMonitor(directories: $0, sinceKey: logging.crashReportCursor) }
        return ClosureService {
            crashes?.log(to: logger, now: .now, identity: identity)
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
