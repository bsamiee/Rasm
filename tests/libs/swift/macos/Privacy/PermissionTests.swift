internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CustomDump
internal import Darwin
internal import Foundation
internal import Host
internal import MacOSSPI
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Privacy

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Person: Sendable {
    private let state = Mutex<(answers: [String: Permission.Status], asked: [String], open: Int, mostOpen: Int)>(([:], [], 0, 0))

    var asked: [String] { state.withLock(\.asked) }
    var mostPromptsOpen: Int { state.withLock(\.mostOpen) }

    func answer(_ name: String, _ status: Permission.Status) { state.withLock { $0.answers[name] = status } }

    func permission(
        _ name: String, _ status: Permission.Status = .notDetermined, service: String? = nil, answering answer: Permission.Status = .granted, whileAsked: @escaping @Sendable () async -> Void = {}
    ) -> Permission {
        self.answer(name, status)
        return Permission(name, title: "Tests", pane: "Tests", service: service) {
            self.state.withLock { $0.answers[name] ?? .notDetermined }
        } request: {
            self.state.withLock { state in
                state.asked.append(name)
                (state.open, state.mostOpen) = (state.open + 1, max(state.mostOpen, state.open + 1))
            }
            await whileAsked()
            self.state.withLock { state in (state.answers[name], state.open) = (answer, state.open - 1) }
        }
    }
}

private let preflights: [(access: tcc_access_preflight_result?, isRestricted: Bool, status: Permission.Status)] = [
    (.granted, true, .granted), (.denied, true, .restricted), (.denied, false, .denied), (.unknown, true, .restricted), (.unknown, false, .notDetermined),
    (tcc_access_preflight_result(rawValue: 99), true, .unavailable), (nil, true, .unavailable)
]

private let pastes: [(behavior: NSPasteboard.AccessBehavior, type: NSPasteboard.PasteboardType?, reads: Int)] = [
    (.default, .string, 1), (.default, nil, 0), (.ask, .string, 0), (.alwaysDeny, .string, 0)
]

private let notificationNames: [(length: Int32, bytes: [UInt8], answered: Int32, name: String?)] = [
    (4, Array("test".utf8), 4, "test"), (2, [0xC3, 0xA9], 2, "é"), (4, Array("test".utf8), 3, nil), (4, Array("te\0t".utf8), 4, nil), (4, Array("tests".utf8), 4, nil), (2, [0xC3, 0x28], 2, nil),
    (0, [], 0, nil), (-1, [], -1, nil), (512, [], 512, nil)
]

private let resets: [(service: String?, application: String, result: Result<[String], Errno>)] = [
    ("kTCCServiceTests", "com.example.app", .success(["reset", "Tests", "com.example.app"])), (nil, "com.example.app", .failure(.notSupported)), ("kTCCServiceTests", "", .failure(.invalidArgument)),
    ("kTCCServiceAll", "com.example.app", .failure(.invalidArgument)), ("kTCCService", "com.example.app", .failure(.invalidArgument)), ("kTCCServiceTests", "com\0app", .failure(.invalidArgument))
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionTests {

    // --- [REQUESTS]

    @Test func asksOnceForEachUndecidedPermissionInTheOrderGiven() async {
        let person = Person()
        let permissions = [person.permission("second", answering: .denied), person.permission("refused", .denied), person.permission("held", .granted), person.permission("first")]
        let missing = await Permission.request(permissions + permissions, forResponsibleProcess: true)
        await Permission.request(permissions, forResponsibleProcess: true)
        expectNoDifference(person.asked, ["second", "first"])
        expectNoDifference(missing.map { $0[case: \.denied]?.0.id }, ["second", "refused"])
    }

    @Test(arguments: [(0, false, ["camera"]), (1, false, []), (1, true, ["camera"]), (nil, false, [])] as [(pid_t?, Bool, [String])]) func anotherProcessIsAskedForOnlyWhereTheCallerSaysSo(
        distance: pid_t?, forResponsibleProcess: Bool, asked: [String]
    ) async {
        let person = Person()
        let camera = person.permission("camera", answering: .denied)
        let missing = await Permission.request([camera], forResponsibleProcess: forResponsibleProcess) { distance.map { distance in (getpid() + distance, "Host") } }
        expectNoDifference(person.asked, asked)
        expectNoDifference(missing, [asked.isEmpty ? .notDetermined(camera, to: distance.map { _ in "Host" }) : .denied(camera, to: "Host")])
    }

    @Test func callersOpenOnePromptAtATime() async {
        let person = Person()
        await withDiscardingTaskGroup { group in
            (0..<4).forEach { caller in
                let batch = (0..<3).map { index in person.permission("\(caller).\(index)") { await Task.yield() } }
                group.addTask { await Permission.request(batch, forResponsibleProcess: true) }
            }
        }
        expectNoDifference(person.asked.count, 12)
        expectNoDifference(person.mostPromptsOpen, 1)
    }

    @Test func cancellingAnOpenPromptAsksNothingMoreAndStillReadsEveryAnswer() async {
        let person = Person()
        let missing = await Task { await Permission.request([person.permission("open") { Task.cancelCurrent() }, person.permission("waiting")], forResponsibleProcess: true) { nil } }.value
        expectNoDifference(person.asked, ["open"])
        expectNoDifference(missing.map { $0[case: \.notDetermined]?.0.id }, ["waiting"])
    }

    @Test func recoveryNamesTheSettingAndTheApplicationAndNoIdentifier() throws {
        let suggestion = try #require(Person().permission("camera", .denied).missing(to: "Studio")?.recoverySuggestion)
        #expect(suggestion.contains("Tests"))
        #expect(suggestion.contains("Studio"))
        expectNoDifference(["camera", "x-apple"].filter { suggestion.contains($0) }, [])
        expectNoDifference(Person().permission("camera", .unavailable).missing(to: "Studio")?.recoverySuggestion, nil)
    }

    // --- [STATUS]

    @Test func fourSettingsHaveNoPromptToOpen() { expectNoDifference(Permission.all.filter { !$0.isRequestable }, [.appleEvents, .fullDiskAccess, .networkVolumes, .removableVolumes]) }

    @Test(arguments: preflights) func aRestrictionReplacesOnlyARefusalOrAnOpenQuestion(access: tcc_access_preflight_result?, isRestricted: Bool, status: Permission.Status) {
        expectNoDifference(Permission.Status(preflight: access).restricting(if: isRestricted), status)
    }

    @Test(arguments: [(true, .denied, .notDetermined), (false, .denied, .denied), (false, .granted, .notDetermined)] as [(Bool, Permission.Status, Permission.Status)])
    func asksAboutANamedApplicationAfterARefusalForAll(isNamed: Bool, stored: Permission.Status, status: Permission.Status) {
        expectNoDifference(Permission.accessibilityStatus(isTrusted: false, isNamed: isNamed, stored: stored), status)
        expectNoDifference(Permission.accessibilityStatus(isTrusted: true, isNamed: isNamed, stored: stored), .granted)
    }

    @Test func aStoredGrantCannotOverruleAScreenThatCannotBeCaptured() {
        expectNoDifference([Permission.Status.granted, .denied].map { stored in Permission.Status(screenCapture: false, stored: stored) }, [.unavailable, .denied])
    }

    @Test func namedApplicationsFormOneRequestWhateverTheirOrder() {
        let permissions = [Permission.accessibility, .accessibility(of: ["a", "b"]), .accessibility(of: ["b", "a", "b"]), .accessibility(of: ["a"]), .accessibility(of: ["a, b"])]
        expectNoDifference(Set(permissions).count, 4)
        #expect(Permission.accessibility(of: ["com.example.a"]).isRequestable)
    }

    @Test(arguments: ["", "a,b", "a b", "a\0b"]) func aMalformedApplicationNameIsNeitherReadNorAsked(name: String) {
        let malformed = Permission.accessibility(of: ["com.example.a", name])
        expectNoDifference(malformed.status(), .unavailable)
        #expect(!malformed.isRequestable)
    }

    @Test(arguments: [true, false]) func trustIsReadWithTheStatedPrompt(prompting: Bool) {
        var asked: Bool?
        let isTrusted = Permission.isTrusted(for: ["com.example.a"], prompting: prompting) { options in
            asked = unsafe (options as? [String: Any])?[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] as? Bool
            return true
        }
        #expect(isTrusted)
        expectNoDifference(asked, prompting)
    }

    @Test(arguments: pastes) func onlyAnUndecidedPasteboardWithContentsIsReadToAsk(behavior: NSPasteboard.AccessBehavior, type: NSPasteboard.PasteboardType?, reads: Int) async {
        await confirmation(expectedCount: reads) { read in
            _ = Permission.requestPaste(behavior, firstType: type) { _ in
                read()
                return nil
            }
        }
    }

    // --- [OBSERVATION]

    @Test func aSharedNotificationReadsEveryPermissionAgain() async throws {
        let person = Person()
        let permissions = [person.permission("a", .granted, service: "one"), person.permission("b", .denied, service: "one"), person.permission("c", service: "two"), person.permission("d")]
        let names = Recorded<Set<String>>()
        let (wakes, wake) = AsyncStream<Void>.makeStream()
        let observed = try Permission.observe(
            Set(permissions), requiringAll: false, name: { service in service == "one" ? "notify.one" : nil },
            readings: { shared, read throws(HostError) in
                names.append(shared)
                return wakes.map { _ in read() }
            })
        var changes = observed.changes.makeAsyncIterator()
        wake.yield()
        expectNoDifference(names.elements, [["notify.one"]])
        expectNoDifference(observed.unobserved, Set(permissions.suffix(2)))
        let first = await changes.next()
        expectNoDifference(first, Dictionary(uniqueKeysWithValues: zip(permissions, [.granted, .denied, .notDetermined, .notDetermined])))
        ["a", "d"].forEach { name in person.answer(name, .unavailable) }
        wake.yield()
        let second = await changes.next()
        expectNoDifference(second, Dictionary(uniqueKeysWithValues: zip(permissions, [.unavailable, .denied, .notDetermined, .unavailable])))
    }

    @Test(
        arguments: [(true, nil, 0, .notificationUnavailable(Permission("a", title: "Tests", pane: "Tests") { .denied })), (false, "notify.one", 1, .host(.absent(.notification("notify.one"))))]
            as [(Bool, String?, Int, PrivacyError)]) func aStrictObservationRefusesAMissingNameBeforeRegistering(requiringAll: Bool, name: String?, registrations: Int, failure: PrivacyError)
    {
        let registered = Recorded<Set<String>>()
        #expect(throws: failure) {
            try Permission.observe(
                [Person().permission("a", service: "one")], requiringAll: requiringAll, name: { _ in name },
                readings: { names, _ throws(HostError) -> AsyncStream<[Permission: Permission.Status]> in
                    registered.append(names)
                    throw .absent(.notification("notify.one"))
                })
        }
        expectNoDifference(registered.elements.count, registrations)
    }

    @Test(arguments: notificationNames) func aNotificationNameFillsExactlyTheLengthItStated(length: Int32, bytes: [UInt8], answered: Int32, name: String?) {
        let read = Permission.notificationName(length: length) { buffer, _ in
            zip(buffer.indices, bytes).forEach { index, byte in buffer[index] = CChar(bitPattern: byte) }
            return answered
        }
        expectNoDifference(read, name)
    }

    // --- [RESETTING]

    @Test(arguments: resets) func aResetNamesOneServiceAndOneApplication(service: String?, application: String, result: Result<[String], Errno>) {
        let permission = Person().permission("camera", .denied, service: service)
        let arguments = Result { () throws(ProcessError) in try permission.resetArguments(for: application) }
        expectNoDifference(arguments.mapError { error in error[case: \.system] ?? .ioError }, result)
    }
}
