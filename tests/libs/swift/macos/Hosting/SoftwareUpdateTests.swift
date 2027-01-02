internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import Sparkle
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private let downloads: [(bytes: [UInt8], mimeType: String?, encoding: String?, name: String, text: String, type: UTType)] = [
    (Array("# 1.3".utf8), "text/markdown", "utf-8", "notes", "# 1.3", .markdown), (Array("# 1.3".utf8), "text/plain", nil, "notes.md", "# 1.3", .markdown),
    (Array("Fixed".utf8), "text/plain", nil, "notes.txt", "Fixed", .plainText), (Array("<p>Fixed</p>".utf8), nil, nil, "notes", "<p>Fixed</p>", .html),
    ([0x43, 0x61, 0x66, 0xE9], "text/plain", "iso-8859-1", "notes.txt", "Café", .plainText)
]

@MainActor private final class Host {
    let bundle = URL(filePath: "/Applications/Fixture.app", directoryHint: .isDirectory)
    var policy = NSApplication.ActivationPolicy.accessory
    var allowsPolicyChange = true
    var badge: String?
    var isReplaced: Result<Bool, Refusal> = .success(true)
    private(set) var relaunches = 0

    func delegate(updating bundle: URL? = nil, installsWhenIdle: Bool = false, configuration: SoftwareUpdate.Configuration = .init()) -> SoftwareUpdate.Delegate {
        let application = SoftwareUpdate.Application(
            mainBundle: self.bundle, policy: { self.policy },
            setPolicy: { policy in
                self.policy = self.allowsPolicyChange ? policy : self.policy
                return self.allowsPolicyChange
            }, badge: { self.badge }, setBadge: { badge in self.badge = badge }, isReplaced: { try self.isReplaced.get() }, relaunch: { self.relaunches += 1 })
        return SoftwareUpdate.Delegate(
            bundle: bundle ?? self.bundle, logger: Logger(label: "update") { _ in InMemoryLogHandler() }, configuration: configuration, application: application, installsWhenIdle: installsWhenIdle)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SoftwareUpdateTests {

    // --- [CYCLES]

    @Test @MainActor func theUpdaterReadsItsOwnFeedAndAllChosenChannels() {
        let host = Host()
        let feed = host.bundle.appending(component: "appcast.xml")
        let delegate = host.delegate(configuration: .init(channels: ["preview", "testing"], feed: feed))
        let driver = SoftwareUpdate.Presentation()
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: delegate)
        expectNoDifference(delegate.allowedChannels(for: updater), ["preview", "testing"])
        expectNoDifference(delegate.feedURLString(for: updater), feed.absoluteString)
        expectNoDifference(host.delegate().allowedChannels(for: updater), [])
        #expect(host.delegate().feedURLString(for: updater) == nil)
    }

    @Test(arguments: [
        ("SUSparkleErrorDomain", 1001, false), ("SUSparkleErrorDomain", 4007, false), ("SUSparkleErrorDomain", 4008, false), ("SUSparkleErrorDomain", 3001, true), (NSURLErrorDomain, 1001, true)
    ]) func aCheckFailsUnlessItsEndIsAnAnswer(domain: String, code: Int, isFailure: Bool) {
        let failure = SoftwareUpdate.failure(NSError(domain: domain, code: code))
        #expect((failure != nil) == isFailure)
    }

    @Test @MainActor func aSuccessfulCheckAloneNeverReopensTheApplication() async {
        func found(_ delegate: SoftwareUpdate.Delegate, _ errors: [NSError?]) async -> Int {
            errors.forEach { error in delegate.finishCycle(error) }
            delegate.installations?.continuation.finish()
            return await Array(delegate.installations?.stream ?? AsyncStream { $0.finish() }).count
        }
        let host = Host()
        let answered = NSError(domain: "SUSparkleErrorDomain", code: 1001)
        let refused = await found(host.delegate(installsWhenIdle: true), [answered])
        expectNoDifference(refused, 0)
        let finished = await found(host.delegate(installsWhenIdle: true), [answered, nil])
        expectNoDifference(finished, 0)
        let foreign = await found(host.delegate(updating: URL(filePath: "/Applications/Other.app", directoryHint: .isDirectory), installsWhenIdle: true), [nil])
        expectNoDifference(foreign, 0)
    }

    @Test(arguments: [(.success(true), 1), (.success(false), 0), (.failure(Refusal("code")), 0)] as [(Result<Bool, Refusal>, Int)]) @MainActor func onlyAReplacedAppOpensAgain(
        isReplaced: Result<Bool, Refusal>, relaunches: Int
    ) async {
        let host = Host()
        host.isReplaced = isReplaced
        await host.delegate().relaunchIfReplaced()
        expectNoDifference(host.relaunches, relaunches)
    }

    @Test(arguments: [true, false]) @MainActor func aDownloadedUpdateIsInstalledEarlyOnlyWhereTheAppSaysWhenItIsIdle(installsWhenIdle: Bool) async {
        let delegate = Host().delegate(installsWhenIdle: installsWhenIdle)
        var installations = 0
        #expect(delegate.willInstallOnQuit { installations += 1 } == installsWhenIdle)
        expectNoDifference(installations, 0)
        delegate.installations?.continuation.finish()
        await delegate.installations?.stream.forEach { install in await install() }
        expectNoDifference(installations, installsWhenIdle ? 1 : 0)
    }

    @Test @MainActor func aSupersededButtonCannotAnswerAnotherUpdate() throws {
        let presentation = SoftwareUpdate.Presentation()
        var replies: [String] = []
        presentation.showUserInitiatedUpdateCheck { replies.append("cancel") }
        let cancel: (@MainActor () -> Void)? =
            switch presentation.phase {
            case .checking(let action): action
            default: nil
            }
        let stale = try #require(cancel)
        presentation.showUpdaterError(Refusal("offline")) { replies.append("done") }
        stale()
        let done: (@MainActor () -> Void)? =
            switch presentation.phase {
            case .failed(_, let action): action
            default: nil
            }
        let acknowledge = try #require(done)
        acknowledge()
        acknowledge()
        expectNoDifference(replies, ["done"])
    }

    @Test @MainActor func quitCanBeRetriedUntilSparkleReportsTermination() throws {
        let presentation = SoftwareUpdate.Presentation()
        var retries = 0
        presentation.showInstallingUpdate(withApplicationTerminated: false) { retries += 1 }
        let retry: (@MainActor () -> Void)? =
            switch presentation.phase {
            case .installing(let action): action
            default: nil
            }
        let quit = try #require(retry)
        quit()
        quit()
        presentation.showInstallingUpdate(withApplicationTerminated: true) { Issue.record("Already quit") }
        quit()
        expectNoDifference(retries, 2)
    }

    // --- [RELEASE_NOTES]

    @Test(arguments: downloads) func aDownloadIsReadInTheFormatAndEncodingItsServerStates(bytes: [UInt8], mimeType: String?, encoding: String?, name: String, text: String, type: UTType) throws {
        let folder = try #require(URL(string: "https://example.com/releases/"))
        let notes = SoftwareUpdate.ReleaseNotes(Data(bytes), mimeType: mimeType, textEncodingName: encoding, from: folder.appending(component: name))
        expectNoDifference(notes.text, text)
        expectNoDifference(notes.type, type)
        expectNoDifference(notes.location, folder)
    }

    // --- [REMINDERS]

    @Test @MainActor func aReminderBadgesTheDockUntilItsUpdateIsSeen() {
        let (host, update, other) = (Host(), NSObject(), NSObject())
        let delegate = host.delegate()
        delegate.showing(update, driverWillShow: true, userInitiated: false)
        expectNoDifference(host.policy, .regular)
        let badge = host.badge
        #expect(badge != nil)
        delegate.attention(for: other)
        expectNoDifference(host.badge, badge)
        delegate.attention(for: update)
        expectNoDifference(host.badge, nil)
        delegate.standardUserDriverWillFinishUpdateSession()
        expectNoDifference(host.policy, .accessory)
    }

    @Test @MainActor func aSessionLeavesABadgeAndAPolicySomebodyElseSet() {
        let host = Host()
        let delegate = host.delegate()
        delegate.showing(NSObject(), driverWillShow: true, userInitiated: false)
        host.badge = "3"
        delegate.standardUserDriverWillFinishUpdateSession()
        host.policy = .regular
        delegate.standardUserDriverWillFinishUpdateSession()
        expectNoDifference(host.badge, "3")
        expectNoDifference(host.policy, .regular)
    }

    @Test @MainActor func aRefusedPromotionShowsNoBadge() {
        let host = Host()
        host.allowsPolicyChange = false
        host.delegate().showing(NSObject(), driverWillShow: true, userInitiated: false)
        expectNoDifference(host.badge, nil)
        expectNoDifference(host.policy, .accessory)
    }
}
