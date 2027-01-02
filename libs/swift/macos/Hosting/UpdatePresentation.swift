public import Foundation
public import Observation
public import Sparkle
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension SoftwareUpdate {
    public struct ReleaseNotes: Equatable, Sendable {
        public let text: String
        public let type: UTType
        public let location: URL?

        init(_ data: Data, mimeType: String?, textEncodingName: String?, from url: URL) {
            let stated = textEncodingName.flatMap { name in String.Encoding(ianaName: name) } ?? .utf8
            let types = [mimeType.flatMap { name in UTType(mimeType: name) }, UTType(filenameExtension: url.pathExtension)]
            text = String(data: data, encoding: stated) ?? String(decoding: data, as: UTF8.self)
            type = [UTType.markdown, .plainText].first { type in types.contains(type) } ?? .html
            location = url.deletingLastPathComponent()
        }

        private static let formats: [String: UTType] = ["markdown": .markdown, "plain-text": .plainText]

        init(_ text: String, for item: SUAppcastItem) {
            self.text = text
            type = item.itemDescriptionFormat.flatMap { Self.formats[$0] } ?? .html
            location = (item.fullReleaseNotesURL ?? item.infoURL)?.deletingLastPathComponent()
        }
    }

    @MainActor @Observable public final class Presentation: NSObject {
        public struct Unavailable: Sendable {
            public let error: any Error
            public let reason: SPUNoUpdateFoundReason?
            public let latest: SUAppcastItem?

            init(_ error: any Error) {
                self.error = error
                let info = (error as NSError).userInfo
                reason = (info[SPUNoUpdateFoundReasonKey] as? SPUNoUpdateFoundReason.RawValue).flatMap(SPUNoUpdateFoundReason.init(rawValue:))
                latest = info[SPULatestAppcastItemFoundKey] as? SUAppcastItem
            }

            public var title: LocalizedStringResource {
                switch reason {
                case .onLatestVersion?: .init("Up to date", bundle: .module)
                case .onNewerThanLatestVersion?: .init("Newer than the latest release", bundle: .module)
                case .systemIsTooOld?: .init("Update requires a newer macOS", bundle: .module)
                case .systemIsTooNew?: .init("Update requires an older macOS", bundle: .module)
                case .hardwareDoesNotSupportARM64?: .init("Update requires Apple silicon", bundle: .module)
                case .unknown?, nil: .init("No update available", bundle: .module)
                @unknown default: .init("No update available", bundle: .module)
                }
            }
        }

        public struct Failure: Sendable {
            public let error: any Error

            public var advice: LocalizedStringResource {
                switch SoftwareUpdate.code(for: error) {
                case .runningFromDiskImageError: .init("Move this app to Applications, then reopen it and check for updates.", bundle: .module)
                case .appcastParseError, .invalidFeedURLError, .invalidUpdaterError: .init("This release cannot read the update feed. Install the latest version of the app.", bundle: .module)
                case .appcastError, .downloadError: .init("Check your internet connection, then check for updates again.", bundle: .module)
                case .installationWriteNoPermissionError: .init("Ask an administrator to install this update.", bundle: .module)
                default: .init("Check for updates again. If the update still fails, reinstall the app.", bundle: .module)
                }
            }
        }

        @MainActor @Observable public final class Release {
            public let item: SUAppcastItem
            public let state: SPUUserUpdateState
            public fileprivate(set) var notes: Result<ReleaseNotes, any Error>?

            init(_ item: SUAppcastItem, _ state: SPUUserUpdateState) {
                (self.item, self.state) = (item, state)
                notes = item.itemDescription.map { text in .success(ReleaseNotes(text, for: item)) }
            }
        }

        public struct Offer: Sendable {
            public enum Primary: Sendable {
                case install(LocalizedStringResource, @MainActor () -> Void)
                case information(URL)
                case dismiss
            }

            public let release: Release?
            public let primary: Primary
            public let later: LocalizedStringResource
            public let skip: LocalizedStringResource
            public let deferUpdate: @MainActor () -> Void
            public let skipUpdate: @MainActor () -> Void
        }

        public struct Download: Sendable {
            public fileprivate(set) var received: UInt64 = 0
            public fileprivate(set) var expected: UInt64?
            public let cancel: (@MainActor () -> Void)?

            fileprivate consuming func advancing(by length: UInt64, expected estimate: UInt64?) -> Phase {
                received += min(length, UInt64.max - received)
                expected = (estimate ?? expected).flatMap { value in value > 0 && value >= received ? value : nil }
                return .downloading(self)
            }

            public var fraction: Double? { expected.map { Double(received) / Double($0) } }
        }

        public enum Phase: Sendable {
            case idle
            case unconfigured
            case replaced(reopen: @MainActor () -> Void)
            case permission(SPUUpdatePermissionRequest, @MainActor (SUUpdatePermissionResponse) -> Void)
            case checking(cancel: @MainActor () -> Void)
            case available(Offer)
            case downloading(Download)
            case extracting(progress: Double?)
            case installing(retry: (@MainActor () -> Void)?)
            case installed(relaunched: Bool, acknowledge: @MainActor () -> Void)
            case notFound(Unavailable, acknowledge: @MainActor () -> Void)
            case failed(Failure, acknowledge: @MainActor () -> Void)
        }

        @MainActor private final class Interaction {
            weak var owner: Presentation?

            init(_ owner: Presentation) { self.owner = owner }

            var retry: (() -> Void)?
            var reply: ((SPUUserUpdateChoice) -> Void)?

            func choose(_ choice: SPUUserUpdateChoice, movingTo next: Phase = .idle) -> @MainActor () -> Void {
                { [weak self] in
                    let answer = self?.reply.take()
                    self?.finish(next) { answer?(choice) }
                }
            }

            func finish(_ next: Phase, answering answer: () -> Void) {
                let target = owner
                owner = nil
                target?.present(next, answering: answer)
            }
        }

        @ObservationIgnored public var onFocus: @MainActor () -> Void = {}
        @ObservationIgnored private var observations: [NSKeyValueObservation] = []
        @ObservationIgnored private var interaction: Interaction?
        @ObservationIgnored private var release: Release?
        public private(set) var phase = Phase.idle
        public private(set) weak var updater: SPUUpdater?

        func attach(to updater: SPUUpdater?) {
            self.updater = updater
            observations =
                updater.map { updater in
                    observe(updater, \.canCheckForUpdates, \.lastUpdateCheckDate, \.automaticallyChecksForUpdates, \.automaticallyDownloadsUpdates, \.updateCheckInterval, \.sendsSystemProfile)
                } ?? []
            phase =
                switch (updater, phase) {
                case (nil, _): .unconfigured
                case (.some, .unconfigured): .idle
                case (.some, let active): active
                }
        }

        private func observe<each Value>(_ updater: SPUUpdater, _ paths: repeat KeyPath<SPUUpdater, each Value>) -> [NSKeyValueObservation] {
            var tokens: [NSKeyValueObservation] = []
            repeat tokens.append(updater.observe(each paths) { [weak self] _, _ in MainActor.assumeIsolated { self?.withMutation(keyPath: \.updater) {} } })
            return tokens
        }

        func replacement(_ reopen: (@MainActor () -> Void)?) {
            phase =
                switch phase {
                case .idle, .replaced: reopen.map(Phase.replaced(reopen:)) ?? .idle
                case .checking, .permission, .unconfigured, .available, .downloading, .extracting, .installing, .installed, .notFound, .failed: phase
                }
        }

        private func present(_ next: Phase, answering answer: () -> Void = {}) {
            interaction = nil
            phase = next
            answer()
        }

        private func prompt(_ content: (Interaction) -> Phase) {
            let current = Interaction(self)
            interaction = current
            phase = content(current)
        }

        private func acknowledge(_ reply: @escaping () -> Void = {}, showing content: (@escaping @MainActor () -> Void) -> Phase) {
            prompt { current in content { [weak current] in current?.finish(.idle, answering: reply) } }
        }

        func failedToStart(_ error: HostingError) { acknowledge { .failed(Failure(error: error), acknowledge: $0) } }

        private func offer(_ reply: @escaping (SPUUserUpdateChoice) -> Void, ready: Bool) {
            let upgrade = release?.item.isMajorUpgrade == true
            let skip: LocalizedStringResource = upgrade ? .init("Skip Upgrade", bundle: .module) : .init("Skip Version", bundle: .module)
            let plan: (next: Phase, install: LocalizedStringResource, later: LocalizedStringResource, skip: LocalizedStringResource) =
                switch (ready, release?.state.stage) {
                case (true, _): (.installing(retry: nil), .init("Install and Relaunch", bundle: .module), .init("Install on Quit", bundle: .module), .init("Cancel Installation", bundle: .module))
                case (false, .installing):
                    (
                        .installing(retry: nil), .init("Install and Relaunch", bundle: .module), .init("Install on Quit", bundle: .module),
                        upgrade ? .init("Cancel and Skip Upgrade", bundle: .module) : .init("Cancel and Skip Version", bundle: .module)
                    )
                case (false, .downloaded): (.extracting(progress: nil), .init("Install", bundle: .module), .init("Keep for Later", bundle: .module), skip)
                case (false, _): (.downloading(Download(cancel: nil)), .init("Install", bundle: .module), .init("Later", bundle: .module), skip)
                }
            let item = release?.item
            prompt { current in
                current.reply = reply
                let primary: Offer.Primary =
                    item?.isInformationOnlyUpdate == true ? item?.infoURL.map(Offer.Primary.information) ?? .dismiss : .install(plan.install, current.choose(.install, movingTo: plan.next))
                return .available(Offer(release: release, primary: primary, later: plan.later, skip: plan.skip, deferUpdate: current.choose(.dismiss), skipUpdate: current.choose(.skip)))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SoftwareUpdate.Presentation: SPUUserDriver {
    public func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        prompt { current in .permission(request) { [weak current] response in current?.finish(.idle) { reply(response) } } }
        onFocus()
    }

    public func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        release = nil
        acknowledge(cancellation) { .checking(cancel: $0) }
    }

    public func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        release = Release(appcastItem, state)
        offer(reply, ready: false)
        onFocus()
    }

    public func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        release?.notes = .success(.init(downloadData.data, mimeType: downloadData.mimeType, textEncodingName: downloadData.textEncodingName, from: downloadData.url))
    }

    public func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) { release?.notes = release?.notes ?? .failure(error) }

    public func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledge(acknowledgement) { .notFound(Unavailable(error), acknowledge: $0) } }

    public func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledge(acknowledgement) { .failed(Failure(error: error), acknowledge: $0) } }

    public func showDownloadInitiated(cancellation: @escaping () -> Void) { acknowledge(cancellation) { .downloading(Download(cancel: $0)) } }
    public func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) { advance(expected: expectedContentLength) }
    public func showDownloadDidReceiveData(ofLength length: UInt64) { advance(by: length) }

    private func advance(by length: UInt64 = 0, expected: UInt64? = nil) {
        phase =
            switch phase {
            case .downloading(let download): download.advancing(by: length, expected: expected)
            case .idle, .replaced, .unconfigured, .permission, .checking, .available, .extracting, .installing, .installed, .notFound, .failed: phase
            }
    }

    public func showDownloadDidStartExtractingUpdate() { present(.extracting(progress: nil)) }

    public func showExtractionReceivedProgress(_ progress: Double) {
        phase =
            switch phase {
            case .extracting: .extracting(progress: progress.isFinite ? min(1, max(0, progress)) : nil)
            case .idle, .replaced, .unconfigured, .permission, .checking, .available, .installing, .installed, .notFound, .failed, .downloading: phase
            }
    }

    public func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { offer(reply, ready: true) }

    public func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        prompt { current in
            current.retry = retryTerminatingApplication
            let retry: @MainActor () -> Void = { [weak current] in current?.retry?() }
            return .installing(retry: applicationTerminated ? nil : retry)
        }
    }

    public func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledge(acknowledgement) { .installed(relaunched: relaunched, acknowledge: $0) } }

    public func showUpdateInFocus() { onFocus() }

    public func dismissUpdateInstallation() {
        release = nil
        present(.idle)
    }
}
