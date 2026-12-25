internal import AppKit
internal import Applications
internal import Encoding
public import Foundation
public import Logging
internal import MemberwiseInit
internal import Processes
public import ServiceLifecycle
public import Sparkle

// --- [TYPES] ---------------------------------------------------------------------------

public struct SoftwareUpdate: Service {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public static let automatic = Self(startsWithoutFeed: false)

        public var startsWithoutFeed = true
        public var reopenReplacedBundleInBackground = true
        public var promotesAccessoryPolicyForUpdates = true
        public var channels: Set<String> = []
    }

    @MainActor private final class Delegate: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
        let bundle: Bundle
        let logger: Logger
        let configuration: Configuration
        private var reopenRequested = false
        private var restore: NSApplication.ActivationPolicy?
        private var badge: (update: SUAppcastItem, label: String)?

        init(bundle: Bundle, logger: Logger, configuration: Configuration) { (self.bundle, self.logger, self.configuration) = (bundle, logger, configuration) }

        var supportsGentleScheduledUpdateReminders: Bool { NSApplication.shared.activationPolicy() == .accessory || restore != nil }

        func allowedChannels(for _: SPUUpdater) -> Set<String> { configuration.channels }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: (any Error)?) {
            switch error.flatMap(SoftwareUpdate.failure) {
            case let failure?: logger.error("Software update check failed", error: failure)
            case nil: ()
            }
            let installed = Bundle.main.bundleURL.resolvingSymlinksInPath()
            let eligible = configuration.reopenReplacedBundleInBackground && error == nil && !reopenRequested && bundle.bundleURL.resolvingSymlinksInPath() == installed
            switch eligible {
            case true:
                reopenRequested = true
                Task { reopenRequested = await reopenIfReplaced(installed) }
            case false: ()
            }
        }

        private func reopenIfReplaced(_ installed: URL) async -> Bool {
            switch await Result(catching: { try await ProcessInstance.current().runsInstalledCode() }) {
            case .success(true): return false
            case .success(false):
                let background = NSWorkspace.OpenConfiguration()
                background.activates = false
                do { _ = try await NSWorkspace.shared.openApplication(at: installed, configuration: background) } catch {
                    logger.error("Installed bundle could not be opened over the running process", error: error)
                    return false
                }
                return true
            case .failure(let error):
                logger.notice("Running code could not be checked against the installed bundle, so the bundle is not reopened", error: error)
                return false
            }
        }

        func standardUserDriverWillHandleShowingUpdate(_ driverWillShow: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            let application = NSApplication.shared
            let candidate: NSApplication.ActivationPolicy? = configuration.promotesAccessoryPolicyForUpdates && driverWillShow ? application.activationPolicy() : nil
            switch candidate {
            case .accessory:
                do throws(HostingError) {
                    try activate(.regular)
                    restore = .accessory
                    let label: String? = state.userInitiated || badge != nil || application.dockTile.badgeLabel != nil ? nil : 1.formatted()
                    switch label {
                    case let label?: (badge, application.dockTile.badgeLabel) = ((update, label), label)
                    case nil: break
                    }
                } catch { logger.warning("Could not promote the application activation policy for a software update", error: error) }
            case .regular, .prohibited, nil: break
            @unknown default: break
            }
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
            switch badge {
            case let current? where current.update === update: dismissBadge()
            default: break
            }
        }

        func standardUserDriverWillFinishUpdateSession() {
            dismissBadge()
            switch exchange(&restore, with: nil) {
            case let policy? where NSApplication.shared.activationPolicy() == .regular:
                do throws(HostingError) { try activate(policy) } catch { logger.warning("Could not restore the application activation policy after showing a software update", error: error) }
            default: break
            }
        }

        private func dismissBadge() {
            let tile = NSApplication.shared.dockTile
            exchange(&badge, with: nil).flatMap { badge in tile.badgeLabel == badge.label ? tile : nil }?.badgeLabel = nil
        }

        private func activate(_ policy: NSApplication.ActivationPolicy) throws(HostingError) {
            let refusal: HostingError? = NSApplication.shared.setActivationPolicy(policy) ? nil : HostingError.activationRefused(policy)
            switch refusal {
            case nil: ()
            case let error?: throw error
            }
        }
    }

    private let bundle: Bundle
    private let configuration: Configuration
    private let logger: Logger?
    private let configure: @MainActor @Sendable (SPUUpdater) -> Void

    public init(bundle: Bundle = .main, configuration: Configuration = .init(), logger: Logger? = nil, configure: @escaping @MainActor @Sendable (SPUUpdater) -> Void = { _ in }) {
        (self.bundle, self.configuration, self.logger, self.configure) = (bundle, configuration, logger, configure)
    }

    public static var automatic: Self { Self(bundle: .main, configuration: .automatic, logger: nil, configure: { _ in }) }

    static func failure(_ error: any Error) -> (any Error)? {
        let answers: [SUError] = [.noUpdateError, .installationCanceledError, .installationAuthorizeLaterError]
        let ended = error as NSError
        return ended.domain == SUSparkleErrorDomain && answers.contains { answer in Int(answer.rawValue) == ended.code } ? nil : error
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SPUUpdater {
    public enum Automation: CaseIterable, Hashable, Sendable {
        case off
        case check
        case download
    }

    public var automation: Automation {
        get { automaticallyChecksForUpdates ? (automaticallyDownloadsUpdates ? .download : .check) : .off }
        set { (automaticallyChecksForUpdates, automaticallyDownloadsUpdates) = (newValue != .off, newValue == .download) }
    }
}
