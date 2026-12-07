import AppKit
import Applications
import CasePathsCore
import Logging
import Observation
import Processes
import ServiceLifecycle
import ServiceManagement
import Subprocess
import SwiftUI
import Telemetry

// --- [COMPOSITION] ---------------------------------------------------------------------

@main
struct RelayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate: AppDelegate
    private let updater = SoftwareUpdate()

    var body: some Scene {
        MenuBarExtra {
            MenuBarExtraContent(store: delegate.store)
        } label: {
            Image(.mark)
                .accessibilityLabel("Relay")
        }
        .menuBarExtraStyle(.window)
    }
}

@Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var store: Result<AccountStore, ProcessFailure>?
    private let logger: Logger
    private let services: ServiceGroup
    @ObservationIgnored private var launch: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?

    override init() {
        let telemetry = Telemetry.bootstrap(scopes: [AppDelegate.self], logRetention: .seconds(45 * 86_400))
        logger = Logger(label: String(reflecting: AppDelegate.self))
        services = ServiceGroup(services: [telemetry, MetricKitReports(to: logger)], logger: logger)
        super.init()
    }

    func applicationDidFinishLaunching(_: Notification) {
        NSApplication.shared.unhideWithoutActivation()
        if SMAppService.mainApp.status == .notRegistered {
            switch Result(catching: SMAppService.mainApp.register) {
                case .success: logger.notice("registered login item")
                case .failure(let error): logger.error("login item register failed", error: error)
            }
        }
        running = Task(name: "Telemetry") { [services, logger] in
            do { try await services.run() } catch { logger.error("telemetry services failed", error: error) }
        }
        launch = Task(name: "Launch Relay") { [self] in
            switch await Result(catching: { () async throws(ProcessFailure) in try await Subprocess.Environment.loginShell(within: .seconds(5)) }).map(AccountStore.init(environment:)) {
                case .failure(let failure) where failure.reason.is(\.cancelled): logger.info("quit canceled launch during login shell read")
                case .failure(let failure):
                    store = .failure(failure)
                    logger.error("login shell environment read failed", error: failure)
                case .success(let started):
                    store = .success(started)
                    started.start()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task(name: "Quit Relay") { [self] in
            launch?.cancel()
            await launch?.value
            if case .success(let launched) = store { await launched.stop() }
            await services.triggerGracefulShutdown()
            await running?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
