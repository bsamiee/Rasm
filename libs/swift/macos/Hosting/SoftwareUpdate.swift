internal import AppKit
internal import Applications
internal import Encoding
public import Foundation
public import Logging
internal import Processes
public import ServiceLifecycle
public import Sparkle

// --- [SERVICES] ------------------------------------------------------------------------

public struct SoftwareUpdate: Service {
    public struct Configuration: Equatable, Sendable {
        public var startsWithoutFeed: Bool
        public var reopenReplacedBundleInBackground: Bool
        public var promotesAccessoryPolicyForUpdates: Bool

        public init(startsWithoutFeed: Bool = true, reopenReplacedBundleInBackground: Bool = true, promotesAccessoryPolicyForUpdates: Bool = true) {
            self.startsWithoutFeed = startsWithoutFeed
            self.reopenReplacedBundleInBackground = reopenReplacedBundleInBackground
            self.promotesAccessoryPolicyForUpdates = promotesAccessoryPolicyForUpdates
        }

        public static let automatic = Self(startsWithoutFeed: false)
    }

    @MainActor private final class Delegate: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
        // --- [UPDATE_CYCLE]

        let bundle: Bundle
        let logger: Logger
        let configuration: Configuration
        private var reopenRequested = false

        init(bundle: Bundle, logger: Logger, configuration: Configuration) { (self.bundle, self.logger, self.configuration) = (bundle, logger, configuration) }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: (any Error)?) {
            let runningBundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
            let eligible = configuration.reopenReplacedBundleInBackground && error == nil && !reopenRequested && bundle.bundleURL.resolvingSymlinksInPath() == runningBundle
            let action: (@MainActor () -> Void)? =
                switch Result(catching: { try eligible && !CodeSignature.runsInstalledCode(ProcessInstance.current()) ? runningBundle : nil }) {
                case .success(let bundle?):
                    { [self] in
                        let background = NSWorkspace.OpenConfiguration()
                        background.activates = false
                        reopenRequested = true
                        Task { @MainActor [weak self, logger] in
                            let outcome = await Result { try await NSWorkspace.shared.openApplication(at: bundle, configuration: background) }
                            let report: (@MainActor () -> Void)? =
                                switch outcome {
                                case .success: nil
                                case .failure(let error):
                                    {
                                        self?.reopenRequested = false
                                        logger.error("Installed bundle could not be opened over the running process", error: error)
                                    }
                                }
                            report?()
                        }
                    }
                case .success(nil): nil
                case .failure(let error): { [logger] in logger.notice("Running code could not be checked against the installed bundle, so the bundle is not reopened", error: error) }
                }
            action?()
        }

        // --- [USER_DRIVER]

        private var restore: NSApplication.ActivationPolicy?
        private var badge: (update: SUAppcastItem, label: String)?

        var supportsGentleScheduledUpdateReminders: Bool { NSApplication.shared.activationPolicy() == .accessory || restore != nil }

        func standardUserDriverWillHandleShowingUpdate(_ driverWillShow: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            let application = NSApplication.shared
            let candidate: NSApplication.ActivationPolicy? = configuration.promotesAccessoryPolicyForUpdates && driverWillShow ? application.activationPolicy() : nil
            let promote: (@MainActor () -> Void)? =
                switch candidate {
                case .accessory:
                    { [self] in
                        do throws(HostingError) {
                            try activate(.regular)
                            restore = .accessory
                            let label: String? = state.userInitiated || badge != nil || application.dockTile.badgeLabel != nil ? nil : 1.formatted()
                            let applyBadge: (@MainActor () -> Void)? = label.map { label in { (self.badge, application.dockTile.badgeLabel) = ((update, label), label) } }
                            applyBadge?()
                        } catch { logger.warning("Could not promote the application activation policy for a software update", error: error) }
                    }
                case .regular, .prohibited, nil: nil
                @unknown default: nil
                }
            promote?()
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
            let dismiss: (@MainActor () -> Void)? = badge.flatMap { current in current.update === update ? { [self] in dismissBadge() } : nil }
            dismiss?()
        }

        func standardUserDriverWillFinishUpdateSession() {
            dismissBadge()
            let pending = exchange(&restore, with: nil).flatMap { policy in NSApplication.shared.activationPolicy() == .regular ? policy : nil }
            let outcome = Result { () throws(HostingError) in try pending.map { policy in { () throws(HostingError) in try activate(policy) } }?() }
            let report: (@MainActor () -> Void)? =
                switch outcome {
                case .success: nil
                case .failure(let error): { [logger] in logger.warning("Could not restore the application activation policy after showing a software update", error: error) }
                }
            report?()
        }

        private func dismissBadge() {
            let tile = NSApplication.shared.dockTile
            exchange(&badge, with: nil).flatMap { badge in tile.badgeLabel == badge.label ? tile : nil }?.badgeLabel = nil
        }

        private func activate(_ policy: NSApplication.ActivationPolicy) throws(HostingError) {
            let refusal: HostingError? = NSApplication.shared.setActivationPolicy(policy) ? nil : HostingError(.activationRefused(policy))
            return switch refusal {
            case nil: ()
            case let error?: throw error
            }
        }
    }

    public static var automatic: Self { Self(bundle: .main, configuration: .automatic, logger: nil, configure: { _ in }) }

    private let bundle: Bundle
    private let configuration: Configuration
    private let logger: Logger?
    private let configure: @MainActor @Sendable (SPUUpdater) -> Void

    public init(bundle: Bundle = .main, configuration: Configuration = .init(), logger: Logger? = nil, configure: @escaping @MainActor @Sendable (SPUUpdater) -> Void = { _ in }) {
        (self.bundle, self.configuration, self.logger, self.configure) = (bundle, configuration, logger, configure)
    }

    @MainActor public func run() async throws(HostingError) {
        let logger = logger ?? Logger(label: String(reflecting: Self.self))
        let delegate = Delegate(bundle: bundle, logger: logger, configuration: configuration)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: .main, userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: delegate), delegate: delegate)
        defer {
            delegate.standardUserDriverWillFinishUpdateSession()
            withExtendedLifetime((updater, delegate)) {}
        }
        configure(updater)
        let eligible = configuration.startsWithoutFeed || updater.feedURL != nil ? updater : nil
        let report: (@MainActor () -> Void)? =
            switch Result(catching: { () throws(HostingError) in try HostingError.catching(at: bundle.bundleURL) { try eligible?.start() } }) {
            case .success: nil
            case .failure(let failure): { logger.error("Software update service could not start", error: failure) }
            }
        report?()
        try await HostingError.catching { try await gracefulShutdown() }
    }
}
