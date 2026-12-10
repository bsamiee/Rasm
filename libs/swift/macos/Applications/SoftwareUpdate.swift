import AppKit
package import Logging
import Processes
import Sparkle
import Trust

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
package struct SoftwareUpdate {
    private final class Delegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
        // --- [UPDATE_CYCLE]

        let logger: Logger

        init(logger: Logger) {
            self.logger = logger
            super.init()
        }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error _: (any Error)?) {
            let running = Result { () throws -> Bool in try CodeSignature.runsInstalledCode(ProcessInstance.current()) }
            if case .failure(let error) = running { logger.notice("Running code could not be checked against the installed bundle, so the bundle is not reopened", error: error) }
            guard case .success(false) = running else { return }
            let background = NSWorkspace.OpenConfiguration()
            background.activates = false
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: background) { [logger] _, error in
                if let error { logger.error("Installed bundle could not be opened over the running process", error: error) }
            }
        }

        // --- [USER_DRIVER]

        private var previousActivationPolicy: NSApplication.ActivationPolicy?
        private var reminderBadge: (update: SUAppcastItem, label: String)?

        var supportsGentleScheduledUpdateReminders: Bool { true }

        func standardUserDriverWillHandleShowingUpdate(_: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            let application = NSApplication.shared
            let policy = application.activationPolicy()
            if previousActivationPolicy == nil, policy != .regular {
                guard application.setActivationPolicy(.regular) else {
                    logger.warning("Could not promote the application activation policy for a software update")
                    return
                }
                previousActivationPolicy = policy
            }
            let tile = application.dockTile
            guard !state.userInitiated, reminderBadge == nil, tile.badgeLabel == nil else { return }
            let label = 1.formatted()
            reminderBadge = (update, label)
            tile.badgeLabel = label
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
            if reminderBadge?.update === update { dismissReminderBadge() }
        }

        func standardUserDriverWillFinishUpdateSession() {
            let application = NSApplication.shared
            dismissReminderBadge()
            if let policy = exchange(&previousActivationPolicy, with: nil), application.activationPolicy() == .regular, !application.setActivationPolicy(policy) {
                logger.warning("Could not restore the application activation policy after showing a software update")
            }
        }

        private func dismissReminderBadge() {
            guard let badge = exchange(&reminderBadge, with: nil) else { return }
            let tile = NSApplication.shared.dockTile
            if tile.badgeLabel == badge.label { tile.badgeLabel = nil }
        }
    }

    private let updater: SPUUpdater
    private let delegate: Delegate

    package init(logger: Logger = Logger(label: String(reflecting: Self.self))) {
        delegate = Delegate(logger: logger)
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: delegate), delegate: delegate)
        do { try updater.start() } catch { delegate.logger.error("Software update service could not start", error: error) }
    }
}
