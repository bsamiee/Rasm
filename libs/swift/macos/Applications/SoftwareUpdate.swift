internal import AppKit
internal import Errors
package import Foundation
package import Logging
internal import Processes
package import ServiceLifecycle
internal import Sparkle
internal import Trust

// --- [SERVICES] ------------------------------------------------------------------------

package struct SoftwareUpdate: Service {
    @MainActor private final class Delegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
        // --- [UPDATE_CYCLE]

        let logger: Logger

        init(logger: Logger) { self.logger = logger }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error _: (any Error)?) {
            switch Result(catching: { try CodeSignature.runsInstalledCode(ProcessInstance.current()) ? nil : Bundle.main.bundleURL }) {
            case .success(let replaced):
                _ = replaced.map { bundle in
                    let background = NSWorkspace.OpenConfiguration()
                    background.activates = false
                    NSWorkspace.shared.openApplication(at: bundle, configuration: background) { [logger] _, error in
                        _ = error.map { error in logger.error("Installed bundle could not be opened over the running process", error: error) }
                    }
                }
            case .failure(let error): logger.notice("Running code could not be checked against the installed bundle, so the bundle is not reopened", error: error)
            }
        }

        // --- [USER_DRIVER]

        let supportsGentleScheduledUpdateReminders = true
        private var restore: NSApplication.ActivationPolicy?
        private var badge: String?

        func standardUserDriverWillHandleShowingUpdate(_: Bool, forUpdate _: SUAppcastItem, state: SPUUserUpdateState) {
            let application = NSApplication.shared
            restore = restore ?? application.activationPolicy()
            switch activate(.regular) {
            case let refusal?: logger.warning("Could not promote the application activation policy for a software update", error: refusal)
            case nil: _ = (state.userInitiated || application.dockTile.badgeLabel != nil ? nil : 1.formatted()).map { label in (badge, application.dockTile.badgeLabel) = (label, label) }
            }
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate _: SUAppcastItem) { dismiss() }

        func standardUserDriverWillFinishUpdateSession() {
            let application = NSApplication.shared
            dismiss()
            _ = exchange(&restore, with: nil).flatMap { policy in application.activationPolicy() == .regular ? policy : nil }.flatMap(activate).map { refusal in
                logger.warning("Could not restore the application activation policy after showing a software update", error: refusal)
            }
        }

        private func dismiss() {
            let tile = NSApplication.shared.dockTile
            exchange(&badge, with: nil).flatMap { label in tile.badgeLabel == label ? tile : nil }?.badgeLabel = nil
        }

        private func activate(_ policy: NSApplication.ActivationPolicy) -> DomainError<ApplicationReason>? {
            NSApplication.shared.setActivationPolicy(policy) ? nil : DomainError(subject: Bundle.main.bundlePath, reason: .refused)
        }
    }

    private let logger: Logger
    private let bundle: Bundle

    package init(logger: Logger = Logger(label: String(reflecting: Self.self)), bundle: Bundle = .main) { (self.logger, self.bundle) = (logger, bundle) }

    @MainActor package func run() async throws {
        let delegate = Delegate(logger: logger)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: delegate), delegate: delegate)
        do { try updater.start() } catch { logger.error("Software update service could not start", error: DomainError<ApplicationReason>(subject: bundle.bundlePath, error)) }
        try await gracefulShutdown()
        extendLifetime((updater, delegate))
    }
}
