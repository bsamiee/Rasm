internal import AppKit
internal import Applications
internal import Concurrency
internal import Encoding
public import Foundation
internal import Host
public import Logging
internal import MemberwiseInit
public import ServiceLifecycle
public import Sparkle

// --- [TYPES] ---------------------------------------------------------------------------

public struct SoftwareUpdate: Service {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public static let automatic = Self(startsWithoutFeed: false)

        public var startsWithoutFeed = true
        public var relaunchesReplacedBundle = true
        public var promotesAccessoryPolicyForUpdates = true
        public var channels: Set<String> = []
        public var feed: URL? = nil
        public var badgeLabel: String? = 1.formatted()
    }

    @MainActor struct Application {
        var mainBundle = Bundle.main.bundleURL
        var policy: @MainActor () -> NSApplication.ActivationPolicy = { NSApplication.shared.activationPolicy() }
        var setPolicy: @MainActor (NSApplication.ActivationPolicy) -> Bool = { NSApplication.shared.setActivationPolicy($0) }
        var badge: @MainActor () -> String? = { NSApplication.shared.dockTile.badgeLabel }
        var setBadge: @MainActor (String?) -> Void = { NSApplication.shared.dockTile.badgeLabel = $0 }
        var isReplaced: @MainActor () async throws(any Error) -> Bool = { try await !RunningCode.current().matchesStaticCode() }
        var relaunch: @MainActor () -> Void = { AppLifecycle.terminate(then: .reopen) }
    }

    @MainActor final class Delegate: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
        let bundle: URL
        let logger: Logger
        let configuration: Configuration
        let installations: (stream: AsyncStream<@MainActor () async -> Void>, continuation: AsyncStream<@MainActor () async -> Void>.Continuation)?
        private let application: Application
        private var restore: NSApplication.ActivationPolicy?
        private var badge: (update: AnyObject, label: String)?

        init(bundle: URL, logger: Logger, configuration: Configuration, application: Application, installsWhenIdle: Bool) {
            (self.bundle, self.logger, self.configuration, self.application) = (bundle, logger, configuration, application)
            installations = installsWhenIdle ? AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1)) : nil
        }

        var supportsGentleScheduledUpdateReminders: Bool { restore != nil || application.policy() == .accessory }

        // --- [CYCLES]

        func allowedChannels(for _: SPUUpdater) -> Set<String> { configuration.channels }
        func feedURLString(for _: SPUUpdater) -> String? { configuration.feed?.absoluteString }

        func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: (any Error)?) { finishCycle(error) }

        func updater(_: SPUUpdater, willInstallUpdateOnQuit _: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void) -> Bool { willInstallOnQuit(install) }

        func willInstallOnQuit(_ install: @escaping () -> Void) -> Bool {
            installations?.continuation.yield { install() }
            return installations != nil
        }

        func finishCycle(_ error: (any Error)?) {
            switch error.flatMap(SoftwareUpdate.failure) {
            case let failure?: logger.error("Software update check failed", error: failure)
            case nil: logger.debug("Software update check finished")
            }
        }

        func relaunchIfReplaced(notifying presentation: Presentation? = nil) async {
            do {
                let available = configuration.relaunchesReplacedBundle && Self.location(of: bundle) == Self.location(of: application.mainBundle)
                let replaced = try await available ? application.isReplaced() : false
                try Task.checkCancellation()
                let reopen: (@MainActor () -> Void)? =
                    switch (presentation, replaced, Task.isShuttingDownGracefully) {
                    case (nil, true, false): application.relaunch
                    case (let controls?, _, false) where controls.updater?.sessionInProgress != true: { controls.replacement(replaced ? self.application.relaunch : nil) }
                    case (.some, _, _), (nil, false, _), (nil, true, true): nil
                    }
                reopen?()
            } catch { logger.log(level: Task.isCancelled ? .debug : .error, "Installed code could not be compared with the running code", error: error) }
        }

        private static func location(of bundle: URL) -> URL { bundle.resolvingSymlinksInPath().standardizedFileURL }

        // --- [REMINDERS]

        func standardUserDriverWillHandleShowingUpdate(_ driverWillShow: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
            showing(update, driverWillShow: driverWillShow, userInitiated: state.userInitiated)
        }

        func showing(_ update: AnyObject, driverWillShow: Bool, userInitiated: Bool) {
            let promoted = configuration.promotesAccessoryPolicyForUpdates && driverWillShow && application.policy() == .accessory
            do throws(HostingError) {
                let effects: [@MainActor () throws(HostingError) -> Void] =
                    switch (promoted, userInitiated, badge, configuration.badgeLabel) {
                    case (false, _, _, _): []
                    case (true, false, nil, let label?) where application.badge() == nil:
                        [
                            promote,
                            {
                                self.badge = (update, label)
                                self.application.setBadge(label)
                            }
                        ]
                    case (true, _, _, _): [promote]
                    }
                try effects.forEach { effect throws(HostingError) in try effect() }
            } catch { logger.warning("Could not promote the application activation policy for a software update", error: error) }
        }

        private func promote() throws(HostingError) {
            try HostingError.require(application.setPolicy(.regular), .activationRefused(.regular))
            restore = .accessory
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { attention(for: update) }
        func standardUserDriverWillFinishUpdateSession() { finishSession() }

        func attention(for update: AnyObject) {
            let dismiss: (@MainActor () -> Void)? =
                switch badge {
                case let current? where current.update === update: dismissBadge
                case .some, nil: nil
                }
            dismiss?()
        }

        func finishSession() {
            dismissBadge()
            let change: (@MainActor () throws(HostingError) -> Void)? =
                switch (restore.take(), application.policy()) {
                case (let policy?, .regular): { () throws(HostingError) in try HostingError.require(self.application.setPolicy(policy), .activationRefused(policy)) }
                case (.some, _), (nil, _): nil
                }
            do throws(HostingError) { try change?() } catch { logger.warning("Could not restore the activation policy after a software update", error: error) }
        }

        private func dismissBadge() {
            let dismiss: (@MainActor () -> Void)? =
                switch badge.take() {
                case let owned? where application.badge() == owned.label: { self.application.setBadge(nil) }
                case .some, nil: nil
                }
            dismiss?()
        }
    }

    private let bundle: Bundle
    private let applicationBundle: Bundle
    private let configuration: Configuration
    private let logger: Logger?
    private let userDriver: @MainActor @Sendable (Bundle, any SPUStandardUserDriverDelegate) -> any SPUUserDriver
    private let controls: Presentation?
    private let configure: @MainActor @Sendable (SPUUpdater) -> Void
    private let idle: (@MainActor @Sendable () async -> Void)?

    public init(
        bundle: Bundle = .main, applicationBundle: Bundle = .main, configuration: Configuration = .init(), logger: Logger? = nil,
        userDriver: @escaping @MainActor @Sendable (Bundle, any SPUStandardUserDriverDelegate) -> any SPUUserDriver = { host, delegate in SPUStandardUserDriver(hostBundle: host, delegate: delegate) },
        controls: Presentation? = nil, configure: @escaping @MainActor @Sendable (SPUUpdater) -> Void = { _ in }, installingAfter idle: (@MainActor @Sendable () async -> Void)? = nil
    ) {
        (self.bundle, self.applicationBundle, self.configuration, self.logger) = (bundle, applicationBundle, configuration, logger)
        (self.userDriver, self.controls, self.configure, self.idle) = (userDriver, controls, configure, idle)
    }

    @MainActor public func run() async throws(HostingError) {
        let logger = logger ?? Logger(label: String(reflecting: Self.self))
        let delegate = Delegate(bundle: bundle.bundleURL, logger: logger, configuration: configuration, application: Application(), installsWhenIdle: idle != nil)
        let driver = userDriver(bundle, delegate)
        let presentation = driver as? Presentation ?? controls
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: applicationBundle, userDriver: driver, delegate: delegate)
        defer {
            presentation?.attach(to: nil)
            driver.dismissUpdateInstallation()
            delegate.finishSession()
            extendLifetime(updater)
        }
        configure(updater)
        do throws(HostingError) {
            switch updater.feedURL {
            case nil where !configuration.startsWithoutFeed: presentation?.attach(to: nil)
            case .some, nil:
                try HostingError.catching(at: bundle.bundleURL) { try updater.start() }
                presentation?.attach(to: updater)
            }
            let activations = NotificationCenter.default.signals(of: NSApplication.shared, for: .didBecomeActive)
            let installations = delegate.installations?.stream ?? AsyncStream { $0.finish() }
            await cancelWhenGracefulShutdown { [idle] in
                async let _: Void = installations.forEach { install in
                    await idle?()
                    do {
                        try Task.checkCancellation()
                        await install()
                    } catch { return }
                }
                await activations.filter { _ in await !updater.sessionInProgress }.forEach { _ in await delegate.relaunchIfReplaced(notifying: presentation) }
            }
        } catch {
            presentation?.failedToStart(error)
            logger.error("Software update service could not start", error: error)
        }
        delegate.installations?.continuation.finish()
        try await HostingError.catching { try await gracefulShutdown() }
    }

    static func code(for error: any Error) -> SUError? {
        let ended = error as NSError
        let code = ended.domain == SUSparkleErrorDomain ? SUError.RawValue(exactly: ended.code) : nil
        return code.flatMap(SUError.init(rawValue:))
    }

    static func failure(_ error: any Error) -> (any Error)? {
        switch code(for: error) {
        case .noUpdateError, .installationCanceledError, .installationAuthorizeLaterError: nil
        default: error
        }
    }
}
