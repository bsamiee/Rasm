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
        let replacements = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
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
            let installed = error == nil && configuration.reopenReplacedBundleInBackground ? Bundle.main.bundleURL.resolvingSymlinksInPath() : nil
            switch installed {
            case let url? where bundle.bundleURL.resolvingSymlinksInPath() == url: replacements.continuation.yield(url)
            default: break
            }
        }

        func reopenIfReplaced(_ installed: URL) async -> Bool {
            switch await Result(catching: { try await ProcessInstance.current().runsInstalledCode() }) {
            case .success(false) where !Task.isCancelled && !Task.isShuttingDownGracefully:
                let background = NSWorkspace.OpenConfiguration()
                background.activates = false
                do {
                    let opened = try await NSWorkspace.shared.openApplication(at: installed, configuration: background)
                    return opened.processIdentifier != NSRunningApplication.current.processIdentifier && !opened.isTerminated
                } catch {
                    logger.error("Installed bundle could not be opened over the running process", error: error)
                    return false
                }
            case .success: return false
            case .failure(let error):
                logger.notice("Running code could not be checked against the installed bundle, so the bundle is not reopened", error: error)
                return false
            }
        }

        func standardUserDriverWillHandleShowingUpdate(_ driverWillShow: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            let application = NSApplication.shared
            let candidate: NSApplication.ActivationPolicy? = configuration.promotesAccessoryPolicyForUpdates && driverWillShow ? application.activationPolicy() : nil
            switch candidate {
            case .accessory where !application.setActivationPolicy(.regular):
                logger.warning("Could not promote the application activation policy for a software update", error: HostingError.activationRefused(.regular))
            case .accessory:
                restore = .accessory
                switch badge {
                case nil where !state.userInitiated && application.dockTile.badgeLabel == nil:
                    let label = 1.formatted()
                    (badge, application.dockTile.badgeLabel) = ((update, label), label)
                default: break
                }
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
            let application = NSApplication.shared
            switch restore.take() {
            case let policy? where application.activationPolicy() == .regular && !application.setActivationPolicy(policy):
                logger.warning("Could not restore the application activation policy after showing a software update", error: HostingError.activationRefused(policy))
            default: break
            }
        }

        private func dismissBadge() {
            let tile = NSApplication.shared.dockTile
            switch badge.take() {
            case let badge? where tile.badgeLabel == badge.label: tile.badgeLabel = nil
            default: break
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

    public static var automatic: Self { Self(configuration: .automatic) }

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
        do throws(HostingError) {
            _ = try HostingError.catching(at: bundle.bundleURL) { try eligible?.start() }
            let replacements = eligible != nil && configuration.reopenReplacedBundleInBackground ? delegate.replacements.stream : nil
            _ = await replacements?.cancelOnGracefulShutdown().first { @Sendable installed in await delegate.reopenIfReplaced(installed) }
        } catch { logger.error("Software update service could not start", error: error) }
        delegate.replacements.continuation.finish()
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
