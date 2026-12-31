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

    @MainActor struct Application {
        var mainBundle = Bundle.main.bundleURL
        var policy: @MainActor () -> NSApplication.ActivationPolicy = { NSApplication.shared.activationPolicy() }
        var setPolicy: @MainActor (NSApplication.ActivationPolicy) -> Bool = { NSApplication.shared.setActivationPolicy($0) }
        var badge: @MainActor () -> String? = { NSApplication.shared.dockTile.badgeLabel }
        var setBadge: @MainActor (String?) -> Void = { NSApplication.shared.dockTile.badgeLabel = $0 }
        var current: @MainActor () throws(any Error) -> ProcessInstance = { try ProcessInstance.current() }
        var runsInstalledCode: @MainActor (ProcessInstance) async throws(any Error) -> Bool = { try await $0.runsInstalledCode() }
        var open: @MainActor (URL) async throws(any Error) -> ProcessInstance = { installed in
            let installation = try Installation(at: installed)
            let opened = try await installation.open(stateRestoration: .system) { $0.activates = false }
            try opened.requireLive()
            return opened.process
        }
    }

    @MainActor final class Delegate: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
        let bundle: URL
        let logger: Logger
        let configuration: Configuration
        let replacements = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private let application: Application
        private var restore: NSApplication.ActivationPolicy?
        private var badge: (update: AnyObject, label: String)?

        init(bundle: URL, logger: Logger, configuration: Configuration, application: Application) {
            (self.bundle, self.logger, self.configuration, self.application) = (bundle, logger, configuration, application)
        }

        var supportsGentleScheduledUpdateReminders: Bool { restore != nil || application.policy() == .accessory }

        func allowedChannels(for _: SPUUpdater) -> Set<String> { configuration.channels }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: (any Error)?) { finishCycle(error) }

        func finishCycle(_ error: (any Error)?) {
            let (hosted, installed) = (Self.location(of: bundle), Self.location(of: application.mainBundle))
            switch error.flatMap(SoftwareUpdate.failure) {
            case let failure?: logger.error("Software update check failed", error: failure)
            case nil where error == nil && configuration.reopenReplacedBundleInBackground && hosted == installed: replacements.continuation.yield(installed)
            case nil: ()
            }
        }

        private static func location(of bundle: URL) -> URL { bundle.resolvingSymlinksInPath().standardizedFileURL }

        func reopenIfReplaced(_ installed: URL) async -> Bool {
            var isWatching: Bool { !Task.isCancelled && !Task.isShuttingDownGracefully }
            do {
                let current = try application.current()
                let isReplaced = try await !application.runsInstalledCode(current)
                let opened = try await isReplaced && isWatching ? application.open(installed) : nil
                return isWatching && opened.map { process in process != current } == true
            } catch {
                logger.log(level: isWatching ? .error : .debug, "Replaced bundle could not be reopened", error: error)
                return false
            }
        }

        // --- [REMINDERS]

        func standardUserDriverWillHandleShowingUpdate(_ driverWillShow: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            showing(update, driverWillShow: driverWillShow, userInitiated: state.userInitiated)
        }

        func showing(_ update: AnyObject, driverWillShow: Bool, userInitiated: Bool) {
            let promotes = configuration.promotesAccessoryPolicyForUpdates && driverWillShow && application.policy() == .accessory
            let refusal: HostingError? = promotes && !application.setPolicy(.regular) ? .activationRefused(.regular) : nil
            restore = promotes && refusal == nil ? .accessory : restore
            switch refusal {
            case let refusal?: logger.warning("Could not promote the application activation policy for a software update", error: refusal)
            case nil: mark(promotes && !userInitiated ? update : nil)
            }
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { attention(for: update) }

        func attention(for update: AnyObject) {
            switch badge {
            case let badge? where badge.update === update: dismissBadge()
            default: ()
            }
        }

        func standardUserDriverWillFinishUpdateSession() {
            dismissBadge()
            switch restore.take() {
            case let policy? where application.policy() == .regular && !application.setPolicy(policy):
                logger.warning("Could not restore the application activation policy after showing a software update", error: HostingError.activationRefused(policy))
            default: ()
            }
        }

        private func mark(_ update: AnyObject?) {
            switch (update, badge?.label ?? application.badge()) {
            case (let update?, nil):
                let label = 1.formatted()
                badge = (update, label)
                application.setBadge(label)
            default: ()
            }
        }

        private func dismissBadge() {
            switch badge.take() {
            case let badge? where application.badge() == badge.label: application.setBadge(nil)
            default: ()
            }
        }
    }

    private let bundle: Bundle
    private let configuration: Configuration
    private let logger: Logger?
    private let userDriver: @MainActor @Sendable (Bundle, any SPUStandardUserDriverDelegate) -> any SPUUserDriver
    private let configure: @MainActor @Sendable (SPUUpdater) -> Void

    public init(
        bundle: Bundle = .main, configuration: Configuration = .init(), logger: Logger? = nil,
        userDriver: @escaping @MainActor @Sendable (Bundle, any SPUStandardUserDriverDelegate) -> any SPUUserDriver = { host, delegate in SPUStandardUserDriver(hostBundle: host, delegate: delegate) },
        configure: @escaping @MainActor @Sendable (SPUUpdater) -> Void = { _ in }
    ) {
        (self.bundle, self.configuration, self.logger, self.userDriver, self.configure) = (bundle, configuration, logger, userDriver, configure)
    }

    public static var automatic: Self { Self(configuration: .automatic) }

    static func failure(_ error: any Error) -> (any Error)? {
        let answers: [SUError] = [.noUpdateError, .installationCanceledError, .installationAuthorizeLaterError]
        let ended = error as NSError
        return ended.domain == SUSparkleErrorDomain && answers.contains { answer in Int(answer.rawValue) == ended.code } ? nil : error
    }

    @MainActor public func run() async throws(HostingError) {
        let logger = logger ?? Logger(label: String(reflecting: Self.self))
        let delegate = Delegate(bundle: bundle.bundleURL, logger: logger, configuration: configuration, application: Application())
        let driver = userDriver(bundle, delegate)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: .main, userDriver: driver, delegate: delegate)
        defer {
            driver.dismissUpdateInstallation()
            delegate.standardUserDriverWillFinishUpdateSession()
            withExtendedLifetime(updater) {}
        }
        configure(updater)
        let eligible = configuration.startsWithoutFeed || updater.feedURL != nil ? updater : nil
        let replacements = eligible != nil && configuration.reopenReplacedBundleInBackground ? delegate.replacements.stream : nil
        do throws(HostingError) {
            try HostingError.catching(at: bundle.bundleURL) { try eligible?.start() }
            await cancelWhenGracefulShutdown { _ = await replacements?.first { @Sendable installed in await delegate.reopenIfReplaced(installed) } }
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
