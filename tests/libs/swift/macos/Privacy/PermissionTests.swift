@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CustomDump
internal import Darwin
internal import Foundation
internal import Network
internal import Synchronization
internal import TestSupport
internal import Testing
internal import UserNotifications
internal import dnssd

@testable internal import Privacy

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Person: Sendable {
    private let state = Mutex<(answers: [String: Permission.Status], asked: [String], open: Int, mostOpen: Int)>(([:], [], 0, 0))

    var asked: [String] { state.withLock(\.asked) }
    var mostPromptsOpen: Int { state.withLock(\.mostOpen) }

    func request(_ permissions: [Permission]) async -> [PrivacyError] { await Permission.request(permissions, responsibleName: { nil }) }

    func answer(_ name: String, _ status: Permission.Status) { state.withLock { $0.answers[name] = status } }

    func awaited(_ name: String, changes: (@Sendable () -> AsyncStream<Void>)? = nil) -> Permission {
        Permission(
            .launchdJob(name), title: "Tests", settings: .loginItems, changes: changes, reading: .awaited { self.state.withLock { $0.answers[name] ?? .notDetermined } },
            request: {
                self.state.withLock { state in
                    state.asked.append(name)
                    state.answers[name] = .granted
                }
            })
    }

    func permission(_ name: String, _ status: Permission.Status = .notDetermined, answering answer: Permission.Status = .granted, whileAsked: @escaping @Sendable () async -> Void = {}) -> Permission {
        self.answer(name, status)
        return Permission(
            .other(name), settings: .privacy("Tests", anchor: "Tests"), reading: .immediate { self.state.withLock { $0.answers[name] ?? .notDetermined } },
            request: {
                self.state.withLock { state in
                    state.asked.append(name)
                    (state.open, state.mostOpen) = (state.open + 1, max(state.mostOpen, state.open + 1))
                }
                await whileAsked()
                self.state.withLock { state in (state.answers[name], state.open) = (answer, state.open - 1) }
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionTests {
    private let person = Person()

    // --- [STATUS]

    @Test func aMissingGrantNamesTheAppTheSettingAndItsPathAndNoIdentifier() throws {
        let camera = person.permission("camera", .denied)
        let missing = try #require(camera.missing(when: camera.preflight ?? .unavailable, to: "Studio"))
        expectNoDifference(missing.errorDescription, "Studio needs Tests.")
        expectNoDifference(missing.recoverySuggestion, "Turn it on in System Settings › Privacy & Security › Tests.")
        person.answer("camera", .unavailable)
        expectNoDifference(camera.missing(when: camera.preflight ?? .unavailable, to: "Studio")?.recoverySuggestion, nil)
    }

    @Test func anAnswerOutsideTheTableHasNoState() {
        let table: [Int: Permission.Status] = [0: .granted, 1: .denied]
        expectNoDifference([0, 1, 2].map { answer in Permission.Status(answer, as: table) }, [.granted, .denied, .unavailable])
    }

    @Test func aGrantWhoseUsageTheBundleDoesNotStateIsNeitherReadNorAsked() {
        let undeclared = Permission(.camera, settings: .privacy("Tests", anchor: "Tests"), usageDescription: "TestsUsageDescription", reading: .immediate { .granted }, request: {})
        expectNoDifference(undeclared.preflight, .unavailable)
        #expect(!undeclared.isRequestable)
    }

    @Test func aGrantKeepsItsIdentityThroughStorage() throws {
        let ids: Set<Permission.ID> = [.accessibility(["com.example.a", "com.example.b"]), .appleEvents("com.example.c"), .launchdJob("com.example.job"), .listenEvent]
        let stored = try PropertyListEncoder().encode(ids)
        expectNoDifference(try PropertyListDecoder().decode(Set<Permission.ID>.self, from: stored), ids)
    }

    @Test func namedApplicationsFormOneRequestWhateverTheirOrder() {
        let permissions = [Permission.accessibility, .accessibility(of: ["a", "b"]), .accessibility(of: ["b", "a", "b"]), .accessibility(of: ["a"])]
        expectNoDifference(permissions[1], permissions[2])
        expectNoDifference(Set(permissions).count, 3)
        expectNoDifference(Permission.accessibility(of: []), .accessibility)
    }

    @Test(arguments: [true, false]) func trustInEveryApplicationIsReadWithTheStatedPrompt(prompting: Bool) {
        let isTrusted = Permission.isTrusted(for: [], prompting: prompting) { options in
            let asked = unsafe (options as? [String: Any])?[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] as? Bool
            expectNoDifference(asked, prompting)
            return true
        }
        #expect(isTrusted)
    }

    @available(macOS 27.3, *) @Test(arguments: [[], ["com.example.a"], ["com.example.a", "com.example.b"]]) func trustIsReadForTheApplicationsNamedOrForAll(targets: [String]) {
        let isTrusted = Permission.isTrusted(for: Set(targets)) { options in
            let stated = (options as? [String: Any])?[kAXTrustedCheckOptionTargetBundleIdentifier as String] as? [String]
            expectNoDifference(stated, targets.isEmpty ? [kAXTrustedCheckTargetAllApplications as String] : targets)
            return false
        }
        #expect(!isTrusted)
    }

    @Test func notificationRequirementsShareAuthorizationWithoutSharingAnAnswer() {
        let quiet = Permission.Delivery(authorization: .authorized, alert: .disabled, sound: .enabled, badge: .disabled, center: .enabled)
        expectNoDifference(quiet.status(for: [.alert]), .limited)
        expectNoDifference(quiet.status(for: [.sound]), .granted)
        expectNoDifference(quiet.status(for: [.badge, .sound]), .limited)
        expectNoDifference(quiet.status(for: []), .granted)
        expectNoDifference(quiet.status(for: [.providesAppNotificationSettings]), .limited)
        let provisional = Permission.Delivery(authorization: .provisional, alert: .disabled, sound: .disabled, badge: .enabled, center: .enabled, providesSettings: true)
        expectNoDifference(provisional.status(for: [.alert, .provisional, .providesAppNotificationSettings]), .granted)
        expectNoDifference(provisional.status(for: [.alert]), .limited)
        expectNoDifference(provisional.status(for: [.criticalAlert, .provisional]), .limited)
        #expect(Permission.notifications([.sound]) != .notifications([.alert]))
    }

    @Test func aBrowseOnlyReportsDenialOnPolicyFailure() {
        expectNoDifference(Permission.Status(networkRefusal: .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))), .denied)
        expectNoDifference(Permission.Status(networkRefusal: .posix(.ENETDOWN)), .indeterminate)
        expectNoDifference(Permission.Status(networkRefusal: .posix(.ECONNREFUSED)), .indeterminate)
    }

    @Test func anUndeclaredServiceNeverBrowses() async {
        let missing = Permission.localNetwork(browsing: "_missing._tcp")
        let status = await missing.currentStatus()
        expectNoDifference(status, .unavailable)
        #expect(!missing.isRequestable)
    }

    // --- [OBSERVATION]

    @Test func aStatusIsReadAtOnceAndAfterEachSignalOfItsOwnOrOfTheCaller() async throws {
        let (own, changed) = AsyncStream<Void>.makeStream()
        let (events, refresh) = AsyncStream<Void>.makeStream()
        let background = person.awaited("background") { own }
        var statuses = background.statuses(refreshingOn: events).makeAsyncIterator()
        let opening = await statuses.next(isolation: nil)
        expectNoDifference(opening, .notDetermined)
        person.answer("background", .awaitingApproval)
        changed.yield()
        let registered = await statuses.next(isolation: nil)
        expectNoDifference(registered, .awaitingApproval)
        refresh.yield()
        person.answer("background", .granted)
        refresh.yield()
        let approved = await statuses.next(isolation: nil)
        expectNoDifference(approved, .granted)
    }

    // --- [REQUESTS]

    @Test func asksOnceForEachUndecidedPermissionInTheOrderGiven() async {
        let permissions = [person.permission("second", answering: .denied), person.permission("refused", .denied), person.permission("held", .granted), person.permission("first")]
        let missing = await person.request(permissions + permissions)
        let repeated = await person.request(permissions)
        expectNoDifference(person.asked, ["second", "first"])
        expectNoDifference(missing, [.denied(permissions[0], to: nil), .denied(permissions[1], to: nil)])
        expectNoDifference(repeated, missing)
    }

    @Test func aRequestNamesTheResponsibleApplicationWhenDenied() async {
        let camera = person.permission("camera", answering: .denied)
        let missing = await Permission.request([camera], responsibleName: { "Host" })
        expectNoDifference(person.asked, ["camera"])
        expectNoDifference(missing, [.denied(camera, to: "Host")])
    }

    @Test func callersOpenOnePromptAtATime() async {
        let (questions, ask) = Call<String, Void>.held()
        let batches = (0..<4).map { caller in (0..<3).map { index in "\(caller).\(index)" } }
        let asked = await withDiscardingTaskGroup { group in
            batches.forEach { names in
                let batch = names.map { name in person.permission(name) { do { try await ask(name) } catch { Issue.record(error) } } }
                group.addTask { _ = await person.request(batch) }
            }
            return await Array(
                questions.prefix(batches.joined().count).map { question in
                    question.answer()
                    return question.input
                })
        }
        expectNoDifference(person.asked, asked)
        batches.forEach { batch in expectNoDifference(asked.filter(batch.contains), batch) }
        expectNoDifference(person.mostPromptsOpen, 1)
    }

    @Test func cancellingAnOpenPromptReturnsAtOnceAndAsksNothingMore() async throws {
        let (questions, ask) = Call<String, Void>.held()
        let open = person.permission("open", answering: .notDetermined) { _ = try? await ask("open") }
        let waiting = person.permission("waiting")
        let requesting = Task { await person.request([open, waiting]) }
        _ = try await questions.requireFirst()
        requesting.cancel()
        let missing = await requesting.value
        expectNoDifference(person.asked, ["open"])
        expectNoDifference(missing, [.notDetermined(open, to: nil), .notDetermined(waiting, to: nil)])
    }

    @Test func anUnansweredPromptCanBeRequestedAgain() async {
        let input = person.permission("input", answering: .notDetermined)
        _ = await person.request([input, input])
        _ = await person.request([input])
        expectNoDifference(person.asked, ["input", "input"])
    }

    @Test func aGrantTheSystemAnswersLaterIsAskedForAndReadThroughItsOwnCalls() async {
        let service = person.awaited("background")
        expectNoDifference(service.preflight, nil)
        let opening = await service.currentStatus()
        expectNoDifference(opening, .notDetermined)
        let missing = await person.request([service])
        expectNoDifference(missing, [])
        expectNoDifference(person.asked, ["background"])
        let answered = await service.currentStatus()
        expectNoDifference(answered, .granted)
        expectNoDifference(service, person.awaited("background"))
        #expect(service != person.awaited("updater"))
    }

    @Test func aRequestTheSystemRefusesReportsItsReason() async {
        let refusal = PrivacyError.request(NSError(domain: "Tests", code: 1))
        let notices = Permission(
            .notifications(UNAuthorizationOptions.alert.rawValue), settings: .notifications(), reading: .awaited { .notDetermined }, request: { () async throws(PrivacyError) in throw refusal })
        let withdrawn = Permission(.other("withdrawn"), settings: .notifications(), reading: .awaited { .notDetermined }, request: { () async throws(PrivacyError) in throw .cancelled })
        let missing = await person.request([notices, withdrawn])
        expectNoDifference(missing, [refusal, .notDetermined(withdrawn, to: nil)])
    }
}
