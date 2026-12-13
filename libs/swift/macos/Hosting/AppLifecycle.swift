internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Instrumentation
public import Logging
internal import Processes
public import ServiceLifecycle
internal import System
public import UnixSignals

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor public enum AppLifecycle {
    public struct LoggingConfiguration: Equatable, Sendable {
        public static let defaultRetention: Duration = .seconds(86_400)
        public static let defaultMaxFileSize: UInt = 8 << 20
        public static let defaultBackups: UInt = 7
        public static let defaultDiagnosticThrottleCapacity = 1024

        public var maxFileSize: UInt
        public var backups: UInt
        public var terminalLogLevel: Logger.Level
        public var diagnosticLogLevel: Logger.Level
        public var diagnosticThrottleCapacity: Int
        public var errorMaximumCauseDepth: Int

        public init(
            maxFileSize: UInt = Self.defaultMaxFileSize,
            backups: UInt = Self.defaultBackups,
            terminalLogLevel: Logger.Level = .warning,
            diagnosticLogLevel: Logger.Level = .warning,
            diagnosticThrottleCapacity: Int = Self.defaultDiagnosticThrottleCapacity,
            errorMaximumCauseDepth: Int = 2
        ) {
            self.maxFileSize = max(1, maxFileSize)
            self.backups = backups
            self.terminalLogLevel = terminalLogLevel
            self.diagnosticLogLevel = diagnosticLogLevel
            self.diagnosticThrottleCapacity = max(1, diagnosticThrottleCapacity)
            self.errorMaximumCauseDepth = max(0, errorMaximumCauseDepth)
        }
    }

    public struct WatchdogConfiguration: Equatable, Sendable {
        public static let defaultInterval: Duration = .milliseconds(250)
        public static let defaultThreshold: Duration = .milliseconds(500)
        public static let defaultSampleBufferCapacity = 8
        public static let defaultMaxFrames = 64

        public var interval: Duration
        public var threshold: Duration
        public var sampleBufferCapacity: Int
        public var maxFrames: Int

        public init(
            interval: Duration = Self.defaultInterval,
            threshold: Duration = Self.defaultThreshold,
            sampleBufferCapacity: Int = Self.defaultSampleBufferCapacity,
            maxFrames: Int = Self.defaultMaxFrames
        ) {
            self.interval = max(.nanoseconds(1), interval)
            self.threshold = max(.zero, threshold)
            self.sampleBufferCapacity = max(1, sampleBufferCapacity)
            self.maxFrames = max(0, maxFrames)
        }
    }

    public enum Observability: Sendable {
        case process(logRetention: Duration = LoggingConfiguration.defaultRetention, logging: LoggingConfiguration = .init(), watchdog: WatchdogConfiguration = .init())
        case inherited
    }

    public static let defaultGracefulShutdownSignals: [UnixSignal] = [.sigterm, .sigint]

    private static var processObservabilityInstalled = false

    public static func main(
        scopes: [Any.Type],
        registering: @escaping @MainActor ([LaunchdService]) throws -> [LaunchdService] = { _ in [] },
        observability: Observability = .process(),
        updates: SoftwareUpdate? = .automatic,
        disclaimingResponsibility: Bool = false,
        gracefulShutdownSignals: [UnixSignal] = Self.defaultGracefulShutdownSignals,
        maximumShutdownDuration: Duration? = nil,
        _ services: @escaping @MainActor () throws -> [any Service]
    ) -> Never {
        switch Result(catching: { () throws(HostingError) in try disclaim(disclaimingResponsibility) }) {
        case .failure(let error):
            _ = Result { () throws(Errno) in _ = try FileDescriptor.standardError.writeAll(Data("\(error)\n".utf8)) }
            exit(EXIT_FAILURE)
        case .success:
            let app = NSApplication.shared
            let delegate = Delegate { delegate in
                let loggerScope = scopes.first ?? Self.self
                let hosted = await Result { () async throws(HostingError) in
                    try await host(
                        scopes: scopes, registering: registering, observability: observability, updates: updates, gracefulShutdownSignals: gracefulShutdownSignals,
                        maximumShutdownDuration: maximumShutdownDuration, quitting: delegate.quitting, services)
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
    }

    public static func run(
        scopes: [Any.Type],
        registering: @MainActor ([LaunchdService]) throws -> [LaunchdService] = { _ in [] },
        observability: Observability = .process(),
        updates: SoftwareUpdate? = .automatic,
        disclaimingResponsibility: Bool = false,
        gracefulShutdownSignals: [UnixSignal] = Self.defaultGracefulShutdownSignals,
        maximumShutdownDuration: Duration? = nil,
        _ services: @MainActor () throws -> [any Service]
    ) async throws(HostingError) {
        try disclaim(disclaimingResponsibility)
        try await host(
            scopes: scopes, registering: registering, observability: observability, updates: updates, gracefulShutdownSignals: gracefulShutdownSignals,
            maximumShutdownDuration: maximumShutdownDuration, quitting: nil, services)
    }

    private static func installTelemetry(observability: Observability, scopes: [Any.Type]) throws(HostingError) -> (telemetry: any Service, watchdog: WatchdogConfiguration)? {
        switch observability {
        case .process where processObservabilityInstalled: throw HostingError(.observabilityInstalled)
        case .process(let logRetention, let logging, let watchdog):
            processObservabilityInstalled = true
            let telemetry = Telemetry.bootstrap(scopes: scopes, identity: .current, logRetention: logRetention, configuration: Telemetry.Configuration(logging))
            return (telemetry, watchdog)
        case .inherited: return nil
        }
    }

    private static func host(
        scopes: [Any.Type], registering: @MainActor ([LaunchdService]) throws -> [LaunchdService], observability: Observability, updates: SoftwareUpdate?,
        gracefulShutdownSignals: [UnixSignal], maximumShutdownDuration: Duration?, quitting: AsyncStream<Void>?, _ services: @MainActor () throws -> [any Service]
    ) async throws(HostingError) {
        let installed = try installTelemetry(observability: observability, scopes: scopes)
        let logger = Logger(label: String(reflecting: scopes.first ?? Self.self))
        let declared = try LaunchdService.declared()
        let registration = try HostingError.catching { try registering(declared) }
        let application = try HostingError.catching { try services() }
        let updater: [any Service] = (application.isEmpty ? nil : updates).map { [$0] } ?? []
        let companions: [any Service] =
            switch (application.isEmpty, installed) {
            case (false, let active?): [MetricKitReports(to: logger), diagnostics(to: logger, watchdog: active.watchdog)] + updater
            case (true, _), (false, nil): updater
            }
        let installation = ClosureService { try await register(registration, to: logger) }
        let stop = quitting.map { notifications in ClosureService { _ = await notifications.cancelOnGracefulShutdown().first { _ in true } } }
        let terminate: [any Service] = application + [stop].compactMap(\.self)
        let primary = application.isEmpty ? terminate + [installation] : terminate
        let held = ([installed?.telemetry].compactMap(\.self) + companions).map { ServiceGroupConfiguration.ServiceConfiguration(service: $0) }
        let background = application.isEmpty ? [] : [ServiceGroupConfiguration.ServiceConfiguration(service: installation, successTerminationBehavior: .ignore, failureTerminationBehavior: .ignore)]
        let managed = primary.map { service in
            ServiceGroupConfiguration.ServiceConfiguration(service: service, successTerminationBehavior: .gracefullyShutdownGroup, failureTerminationBehavior: .gracefullyShutdownGroup)
        }
        var configuration = ServiceGroupConfiguration(services: held + background + managed, gracefulShutdownSignals: gracefulShutdownSignals, logger: logger)
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
        let ownTimeouts = declared.compactMap { service in service.declaration?.executable.url.resolvingSymlinksInPath().standardizedFileURL == executable ? service.boundedExitTimeout : nil }
        configuration.maximumGracefulShutdownDuration = (ownTimeouts + [maximumShutdownDuration].compactMap(\.self)).min()
        let context: InstrumentationContext =
            InstrumentationContext.current
            ?? {
                var extracted = InstrumentationContext.topLevel
                InstrumentationSystem.instrument.extract(ProcessInfo.processInfo.environment, into: &extracted, using: EnvironmentCarrier())
                return extracted
            }()
        try await HostingError.catching { try await InstrumentationContext.withValue(context) { try await ServiceGroup(configuration: configuration).run() } }
    }

    private static func disclaim(_ required: Bool) throws(HostingError) {
        try HostingError.catching(as: HostingError.Reason.system) { () throws(Errno) in try (required ? ProcessResponsibility.disclaim : nil)?() }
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
        let failures = result.compactMap { outcome in outcome[case: \.failure] }
        failures.forEach { logger.error("Launchd service registration failed", error: $0) }
        return switch AggregateError(failures) {
        case let aggregate?: throw HostingError(.aggregate(aggregate))
        case nil: ()
        }
    }

    private static func diagnostics(to logger: Logger, watchdog configuration: WatchdogConfiguration) -> ClosureService {
        let watchdog = MainThreadWatchdog(
            configuration: MainThreadWatchdog.Configuration(
                interval: configuration.interval, threshold: configuration.threshold, capacity: configuration.sampleBufferCapacity, maxFrames: configuration.maxFrames))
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
    private enum State {
        case running
        case waitingForServices
        case readyToTerminate
    }

    private let requests = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let launch: @MainActor (Delegate) async -> Void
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
        let complete: (() -> Void)? =
            switch exchange(&state, with: .readyToTerminate) {
            case .running: { application.terminate(nil) }
            case .waitingForServices: { application.reply(toApplicationShouldTerminate: true) }
            case .readyToTerminate: nil
            }
        complete?()
    }
}
