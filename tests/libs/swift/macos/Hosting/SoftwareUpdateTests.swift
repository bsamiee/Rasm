internal import AppKit
internal import AsyncAlgorithms
internal import CustomDump
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private final class Host {
    let bundle = URL(filePath: "/Applications/Fixture.app", directoryHint: .isDirectory)
    var policy = NSApplication.ActivationPolicy.accessory
    var allowsPolicyChange = true
    var badge: String?
    var runsInstalledCode = false
    var opened: Result<ProcessInstance, Refusal> = .success(ProcessInstance(pid: 20, started: 2))
    private(set) var openings: [URL] = []

    func delegate(updating bundle: URL? = nil) -> SoftwareUpdate.Delegate {
        let application = SoftwareUpdate.Application(
            mainBundle: self.bundle, policy: { self.policy },
            setPolicy: { policy in
                self.policy = self.allowsPolicyChange ? policy : self.policy
                return self.allowsPolicyChange
            }, badge: { self.badge }, setBadge: { badge in self.badge = badge }, current: { ProcessInstance(pid: 10, started: 1) }, runsInstalledCode: { _ in self.runsInstalledCode },
            open: { url in
                self.openings.append(url)
                return try self.opened.get()
            })
        return SoftwareUpdate.Delegate(bundle: bundle ?? self.bundle, logger: Logger(label: "update") { _ in InMemoryLogHandler() }, configuration: .init(), application: application)
    }
}

private let replacements: [(runsInstalledCode: Bool, opened: Result<ProcessInstance, Refusal>, openings: Int, isReplaced: Bool)] = [
    (true, .success(ProcessInstance(pid: 20, started: 2)), 0, false), (false, .success(ProcessInstance(pid: 20, started: 2)), 1, true),
    (false, .success(ProcessInstance(pid: 10, started: 1)), 1, false), (false, .failure(Refusal("open")), 1, false)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct SoftwareUpdateTests {
    @Test(arguments: [
        ("SUSparkleErrorDomain", 1001, false), ("SUSparkleErrorDomain", 4007, false), ("SUSparkleErrorDomain", 4008, false), ("SUSparkleErrorDomain", 3001, true), (NSURLErrorDomain, 1001, true)
    ]) func aCheckFailsUnlessItsEndIsAnAnswer(domain: String, code: Int, isFailure: Bool) {
        let failure = SoftwareUpdate.failure(NSError(domain: domain, code: code))
        #expect((failure != nil) == isFailure)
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

    // --- [REPLACEMENT]

    @Test @MainActor func onlyAFinishedCycleOfThisApplicationLooksForItsReplacement() async {
        func found(_ delegate: SoftwareUpdate.Delegate, _ errors: [NSError?]) async -> [URL] {
            errors.forEach { error in delegate.finishCycle(error) }
            delegate.replacements.continuation.finish()
            return await Array(delegate.replacements.stream)
        }
        let host = Host()
        let answered = NSError(domain: "SUSparkleErrorDomain", code: 1001)
        let refused = await found(host.delegate(), [answered])
        expectNoDifference(refused, [])
        let finished = await found(host.delegate(), [answered, nil])
        expectNoDifference(finished, [host.bundle])
        let foreign = await found(host.delegate(updating: URL(filePath: "/Applications/Other.app", directoryHint: .isDirectory)), [nil])
        expectNoDifference(foreign, [])
    }

    @Test(arguments: replacements) @MainActor func aReplacedBundleOpensInAProcessOfItsOwn(runsInstalledCode: Bool, opened: Result<ProcessInstance, Refusal>, openings: Int, isReplaced: Bool) async {
        let host = Host()
        (host.runsInstalledCode, host.opened) = (runsInstalledCode, opened)
        let reopened = await host.delegate().reopenIfReplaced(host.bundle)
        expectNoDifference(reopened, isReplaced)
        expectNoDifference(host.openings, Array(repeating: host.bundle, count: openings))
    }
}
