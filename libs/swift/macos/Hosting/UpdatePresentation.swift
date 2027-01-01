public import Foundation
public import Observation
public import Sparkle

// --- [TYPES] ---------------------------------------------------------------------------

extension SoftwareUpdate {
    @MainActor @Observable public final class Presentation: NSObject {
        public enum Phase: Sendable {
            case idle
            case permission(SPUUpdatePermissionRequest)
            case checking
            case available
            case downloading(received: UInt64, expected: UInt64?)
            case extracting(progress: Double?)
            case ready
            case installing(applicationTerminated: Bool)
            case installed(relaunched: Bool)
            case notFound(any Error)
            case failed(any Error)
        }

        private enum Reply {
            case permission((SUUpdatePermissionResponse) -> Void)
            case choice((SPUUserUpdateChoice) -> Void)
            case cancel(() -> Void)
            case acknowledge((() -> Void)?)
            case retry(() -> Void)
        }

        @ObservationIgnored public var onFocus: @MainActor () -> Void = {}
        @ObservationIgnored private var availability: NSKeyValueObservation?
        @ObservationIgnored private var reply: Reply?
        @ObservationIgnored private var current = Phase.idle
        private var update: (item: SUAppcastItem, state: SPUUserUpdateState, notes: Result<SPUDownloadData, any Error>?)?

        public private(set) weak var updater: SPUUpdater?
        public private(set) var canCheckForUpdates = false

        func attach(to updater: SPUUpdater?) {
            self.updater = updater
            availability = updater?.observe(\.canCheckForUpdates) { [weak self] updater, _ in MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates } }
            canCheckForUpdates = updater?.canCheckForUpdates == true
        }

        // --- [PRESENTATION]

        public var phase: Phase {
            access(keyPath: \.phase)
            return current
        }

        public var item: SUAppcastItem? { update?.item }
        public var state: SPUUserUpdateState? { update?.state }
        public var releaseNotes: Result<SPUDownloadData, any Error>? { update?.notes }

        private var unavailable: NSError? {
            switch phase {
            case .notFound(let error): error as NSError
            default: nil
            }
        }

        public var noUpdateReason: SPUNoUpdateFoundReason? {
            let reason = unavailable?.userInfo[SPUNoUpdateFoundReasonKey] as? SPUNoUpdateFoundReason.RawValue
            return reason.flatMap(SPUNoUpdateFoundReason.init(rawValue:))
        }

        public var latestItem: SUAppcastItem? { unavailable?.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem }

        private var installation: Phase? {
            switch (phase, reply, state?.stage) {
            case _ where item?.isInformationOnlyUpdate == true: nil
            case (.available, .choice, .notDownloaded): .downloading(received: 0, expected: nil)
            case (.available, .choice, .downloaded): .extracting(progress: nil)
            case (.available, .choice, .installing), (.ready, .choice, _): .installing(applicationTerminated: false)
            default: nil
            }
        }

        public var canInstall: Bool { installation != nil }

        public var canCancel: Bool {
            switch (phase, reply) {
            case (.checking, .cancel), (.downloading, .cancel): true
            default: false
            }
        }

        public var canRetryTermination: Bool {
            switch (phase, reply) {
            case (.installing(false), .retry): true
            default: false
            }
        }

        private func present(_ phase: Phase, _ reply: Reply? = nil, offer: (SUAppcastItem, SPUUserUpdateState)? = nil) {
            self.reply = nil
            withMutation(keyPath: \.phase) {
                switch phase {
                case .available: update = offer.map { item, state in (item, state, nil) }
                case .idle, .permission, .checking, .notFound: update = nil
                case .downloading, .extracting, .ready, .installing, .installed, .failed: break
                }
                current = phase
                self.reply = reply
            }
        }

        func failedToStart(_ error: HostingError) { present(.failed(error), .acknowledge(nil)) }

        // --- [ACTIONS]

        public func respond(_ response: SUUpdatePermissionResponse) {
            switch reply {
            case .permission(let answer):
                present(.idle)
                answer(response)
            default: ()
            }
        }

        public func choose(_ choice: SPUUserUpdateChoice) {
            let next: Phase? =
                switch choice {
                case .install: installation
                case .skip, .dismiss: .idle
                @unknown default: nil
                }
            switch (reply, next) {
            case (.choice(let answer), let next?):
                present(next)
                answer(choice)
            default: ()
            }
        }

        public func cancel() {
            switch reply {
            case .cancel(let cancellation):
                present(.idle)
                cancellation()
            default: ()
            }
        }

        public func acknowledge() {
            switch reply {
            case .acknowledge(let acknowledgement):
                present(.idle)
                acknowledgement?()
            default: ()
            }
        }

        public func retryTermination() {
            switch reply {
            case .retry(let retry): retry()
            default: ()
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SoftwareUpdate.Presentation: SPUUserDriver {
    public func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) { present(.permission(request), .permission(reply)) }

    public func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { present(.checking, .cancel(cancellation)) }

    public func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        present(.available, .choice(reply), offer: (appcastItem, state))
    }

    public func showUpdateReleaseNotes(with downloadData: SPUDownloadData) { update?.notes = .success(downloadData) }

    public func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) { update?.notes = .failure(error) }

    public func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { present(.notFound(error), .acknowledge(acknowledgement)) }

    public func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { present(.failed(error), .acknowledge(acknowledgement)) }

    public func showDownloadInitiated(cancellation: @escaping () -> Void) { present(.downloading(received: 0, expected: nil), .cancel(cancellation)) }

    public func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) { advance(expected: expectedContentLength) }

    public func showDownloadDidReceiveData(ofLength length: UInt64) { advance(by: length) }

    private func advance(by length: UInt64 = 0, expected: UInt64? = nil) {
        switch current {
        case .downloading(let received, let estimate):
            let total = received + min(length, UInt64.max - received)
            let size = (expected ?? estimate).flatMap { $0 > 0 && $0 >= total ? $0 : nil }
            present(.downloading(received: total, expected: size), reply)
        default: ()
        }
    }

    public func showDownloadDidStartExtractingUpdate() { present(.extracting(progress: nil)) }

    public func showExtractionReceivedProgress(_ progress: Double) {
        switch current {
        case .extracting: present(.extracting(progress: progress.isFinite ? min(1, max(0, progress)) : nil))
        default: ()
        }
    }

    public func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { present(.ready, .choice(reply)) }

    public func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        present(.installing(applicationTerminated: applicationTerminated), applicationTerminated ? nil : .retry(retryTerminatingApplication))
    }

    public func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { present(.installed(relaunched: relaunched), .acknowledge(acknowledgement)) }

    public func showUpdateInFocus() { onFocus() }

    public func dismissUpdateInstallation() { present(.idle) }
}
