internal import AppKit
internal import Encoding
public import Foundation
public import Logging
internal import Processes
public import ServiceLifecycle
public import Sparkle
internal import Applications

// --- [SERVICES] ------------------------------------------------------------------------

public struct SoftwareUpdate: Service {
    @MainActor private final class Delegate: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
        // --- [UPDATE_CYCLE]

        let bundle: Bundle
        let logger: Logger
        private var reopenRequested = false

        init(bundle: Bundle, logger: Logger) { (self.bundle, self.logger) = (bundle, logger) }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: (any Error)?) {
            let runningBundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
            let eligible = error == nil && !reopenRequested && bundle.bundleURL.resolvingSymlinksInPath() == runningBundle
            switch Result(catching: { try eligible && !CodeSignature.runsInstalledCode(ProcessInstance.current()) ? runningBundle : nil }) {
            case .success(let replaced):
                _ = replaced.map { bundle in
                    let background = NSWorkspace.OpenConfiguration()
                    background.activates = false
                    reopenRequested = true
                    Task { @MainActor [weak self, logger] in
                        do { _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: background) } catch {
                            self?.reopenRequested = false
                            logger.error("Installed bundle could not be opened over the running process", error: error)
                        }
                    }
                }
            case .failure(let error): logger.notice("Running code could not be checked against the installed bundle, so the bundle is not reopened", error: error)
            }
        }

        // --- [USER_DRIVER]

        private var restore: NSApplication.ActivationPolicy?
        private var badge: (update: SUAppcastItem, label: String)?

        var supportsGentleScheduledUpdateReminders: Bool { NSApplication.shared.activationPolicy() == .accessory || restore != nil }

        func standardUserDriverWillHandleShowingUpdate(_ driverWillShow: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            let application = NSApplication.shared
            switch (driverWillShow, application.activationPolicy()) {
            case (true, .accessory):
                do throws(HostingError) {
                    try activate(.regular)
                    restore = .accessory
                    let label: String? = state.userInitiated || badge != nil || application.dockTile.badgeLabel != nil ? nil : 1.formatted()
                    _ = label.map { label in (badge, application.dockTile.badgeLabel) = ((update, label), label) }
                } catch { logger.warning("Could not promote the application activation policy for a software update", error: error) }
            default: break
            }
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { _ = badge.flatMap { current in current.update === update ? current : nil }.map { _ in dismissBadge() } }

        func standardUserDriverWillFinishUpdateSession() {
            dismissBadge()
            do throws(HostingError) { try exchange(&restore, with: nil).flatMap { policy in NSApplication.shared.activationPolicy() == .regular ? policy : nil }.map(activate) } catch {
                logger.warning("Could not restore the application activation policy after showing a software update", error: error)
            }
        }

        private func dismissBadge() {
            let tile = NSApplication.shared.dockTile
            exchange(&badge, with: nil).flatMap { badge in tile.badgeLabel == badge.label ? tile : nil }?.badgeLabel = nil
        }

        private func activate(_ policy: NSApplication.ActivationPolicy) throws(HostingError) {
            switch NSApplication.shared.setActivationPolicy(policy) {
            case true: break
            case false: throw HostingError(.activationRefused(policy))
            }
        }
    }

    public static var automatic: Self { Self(bundle: .main, startsWithoutFeed: false, logger: nil, configure: { _ in }) }

    private let bundle: Bundle
    private let startsWithoutFeed: Bool
    private let logger: Logger?
    private let configure: @MainActor @Sendable (SPUUpdater) -> Void

    public init(bundle: Bundle = .main, logger: Logger? = nil, configure: @escaping @MainActor @Sendable (SPUUpdater) -> Void = { _ in }) {
        self.init(bundle: bundle, startsWithoutFeed: true, logger: logger, configure: configure)
    }

    private init(bundle: Bundle, startsWithoutFeed: Bool, logger: Logger?, configure: @escaping @MainActor @Sendable (SPUUpdater) -> Void) {
        (self.bundle, self.startsWithoutFeed, self.logger, self.configure) = (bundle, startsWithoutFeed, logger, configure)
    }

    @MainActor public func run() async throws(HostingError) {
        let logger = logger ?? Logger(label: String(reflecting: Self.self))
        let delegate = Delegate(bundle: bundle, logger: logger)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: .main, userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: delegate), delegate: delegate)
        defer {
            delegate.standardUserDriverWillFinishUpdateSession()
            withExtendedLifetime((updater, delegate)) {}
        }
        configure(updater)
        let eligible = startsWithoutFeed || updater.feedURL != nil ? updater : nil
        switch Result(catching: { () throws(HostingError) in try HostingError.catching(at: bundle.bundleURL) { try eligible?.start() } }) {
        case .success: break
        case .failure(let failure): logger.error("Software update service could not start", error: failure)
        }
        try await HostingError.catching { try await gracefulShutdown() }
    }
}
