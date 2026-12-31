internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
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

private let preflights: [(access: tcc_access_preflight_result?, isRestricted: Bool, status: Permission.Status)] = [
    (.granted, true, .granted), (.denied, true, .restricted), (.denied, false, .denied), (.unknown, true, .restricted), (.unknown, false, .notDetermined),
    (tcc_access_preflight_result(rawValue: 99), true, .unavailable), (nil, true, .unavailable)
]

private let pastes: [(behavior: NSPasteboard.AccessBehavior, type: NSPasteboard.PasteboardType?, reads: Int)] = [
    (.default, .string, 1), (.default, nil, 0), (.ask, .string, 0), (.alwaysDeny, .string, 0)
]

private let notificationNames: [(length: Int32, bytes: [UInt8], answered: Int32, name: String?)] = [
    (4, Array("test".utf8), 4, "test"), (2, [0xC3, 0xA9], 2, "é"), (4, Array("test".utf8), 3, nil), (4, Array("te\0t".utf8), 4, nil), (4, Array("tests".utf8), 4, nil), (2, [0xC3, 0x28], 2, nil),
    (2, [0xC3, 0xA9, 0], 2, "é"), (511, Array(repeating: 97, count: 511), 511, String(repeating: "a", count: 511)), (0, [], 0, nil), (-1, [], -1, nil), (512, [], 512, nil), (.max, [], .max, nil)
]

private let resets: [(service: String?, application: String, result: Result<[String], Errno>)] = [
    ("kTCCServiceTests", "com.example.app", .success(["reset", "Tests", "com.example.app"])), (nil, "com.example.app", .failure(.notSupported)), ("kTCCServiceTests", "", .failure(.invalidArgument)),
    ("kTCCServiceAll", "com.example.app", .failure(.invalidArgument)), ("All", "com.example.app", .failure(.invalidArgument)), ("kTCCService", "com.example.app", .failure(.invalidArgument)),
    ("kTCCServiceTests", "com\0app", .failure(.invalidArgument))
]

private final class Person: Sendable {
    private let state = Mutex<(answers: [String: Permission.Status], asked: [String], open: Int, mostOpen: Int)>(([:], [], 0, 0))

    var asked: [String] { state.withLock(\.asked) }
    var mostPromptsOpen: Int { state.withLock(\.mostOpen) }

    func request(_ permissions: [Permission]) async -> [PrivacyError] {
        await Permission.request(permissions, forResponsibleProcess: true, caller: 41, responsiblePID: { nil }, responsibleName: { nil })
    }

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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionTests {

    // --- [STATUS]

    @Test func theChecklistKeepsItsOrderAndSeparatesSettingsWithoutAPrompt() {
        expectNoDifference(
            Permission.all,
            [
                .accessibility, .screenCapture, .postEvent, .listenEvent, .appleEvents, .camera, .microphone, .pasteboard, .developerTool, .fullDiskAccess, .desktopFolder, .documentsFolder,
                .downloadsFolder, .networkVolumes, .removableVolumes
            ])
        let settings: [Permission] = [.appleEvents, .fullDiskAccess, .networkVolumes, .removableVolumes]
        let named = Permission.accessibility(of: ["com.example.a"])
        let unsupported: [Permission] = if #available(macOS 27.3, *) { [] } else { [named, .accessibility] }
        expectNoDifference(([named] + Permission.all).filter { !$0.isRequestable }, unsupported + settings)
        unsupported.forEach { permission in expectNoDifference(permission.status(), .unavailable) }
    }

    @Test(arguments: preflights) func aRestrictionReplacesOnlyARefusalOrAnOpenQuestion(access: tcc_access_preflight_result?, isRestricted: Bool, status: Permission.Status) {
        let permission = Person().permission("camera", service: "camera-service")
        let answer = permission.status(
            for: audit_token_t(),
            preflight: { service, _ in
                #expect(service == "camera-service")
                return access
            }, restricted: isRestricted)
        expectNoDifference(answer, status)
    }

    @Test func aStoredGrantCannotOverruleAScreenThatCannotBeCaptured() {
        let stored: [Permission.Status] = [.granted, .denied, .restricted, .notDetermined, .unavailable]
        expectNoDifference(stored.map { Permission.Status(screenCapture: false, stored: $0) }, [.unavailable, .denied, .restricted, .notDetermined, .unavailable])
    }

    @Test func recoveryNamesTheSettingAndTheApplicationAndNoIdentifier() throws {
        let suggestion = try #require(Person().permission("camera", .denied).missing(to: "Studio")?.recoverySuggestion)
        #expect(suggestion.contains("Tests"))
        #expect(suggestion.contains("Studio"))
        expectNoDifference(["camera", "x-apple"].filter { suggestion.contains($0) }, [])
        expectNoDifference(Person().permission("camera", .unavailable).missing(to: "Studio")?.recoverySuggestion, nil)
    }

    @Test(arguments: [(true, .denied, .notDetermined), (false, .denied, .denied), (false, .granted, .notDetermined)] as [(Bool, Permission.Status, Permission.Status)])
    func asksAboutANamedApplicationAfterARefusalForAll(isNamed: Bool, stored: Permission.Status, status: Permission.Status) {
        expectNoDifference(Permission.accessibilityStatus(isTrusted: false, isNamed: isNamed, stored: stored), status)
        expectNoDifference(Permission.accessibilityStatus(isTrusted: true, isNamed: isNamed, stored: stored), .granted)
    }

    @Test func namedApplicationsFormOneRequestWhateverTheirOrder() {
        let permissions = [Permission.accessibility, .accessibility(of: ["a", "b"]), .accessibility(of: ["b", "a", "b"]), .accessibility(of: ["a"]), .accessibility(of: ["a, b"])]
        expectNoDifference(permissions[1], permissions[2])
        expectNoDifference(Set(permissions).count, 4)
        expectNoDifference(Permission.accessibility(of: []), .accessibility)
    }

    @Test(arguments: ["", "a,b", "a b", "a\0b"]) func aMalformedApplicationNameIsNeitherReadNorAsked(name: String) {
        let malformed = Permission.accessibility(of: ["com.example.a", name])
        expectNoDifference(malformed.status(), .unavailable)
        #expect(!malformed.isRequestable)
    }

    @available(macOS 27.3, *) @Test(arguments: [true, false], [[], ["com.example.a"], ["com.example.a", "com.example.b"]]) func trustIsReadWithTheStatedPrompt(prompting: Bool, targets: [String]) {
        let isTrusted = Permission.isTrusted(for: targets, prompting: prompting) { options in
            let fields = options as? [String: Any]
            let asked = unsafe fields?[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] as? Bool
            expectNoDifference(asked, prompting)
            let target = fields?[kAXTrustedCheckOptionTargetBundleIdentifier as String]
            switch targets.count {
            case 0: expectNoDifference(target as? String, kAXTrustedCheckTargetAllApplications as String)
            case 1: expectNoDifference(target as? String, targets.first)
            default: expectNoDifference(target as? [String], targets)
            }
            return true
        }
        #expect(isTrusted)
    }

    @Test func aNamedAccessibilityRequestCannotUseABlanketTokenDecision() async {
        let permission = Permission.accessibility(of: ["com.example.a"])
        await confirmation(expectedCount: 0) { queried in
            let status = permission.status(
                for: audit_token_t(),
                preflight: { _, _ in
                    queried()
                    return .granted
                }, restricted: false)
            expectNoDifference(status, .unavailable)
        }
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
            Set(permissions), requiringAll: false, name: { service in service == "one" ? "notify.one" : nil }, restricted: { _ in false },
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
        wake.yield()
        let repeated = await changes.next()
        expectNoDifference(repeated, first)
        ["a", "d"].forEach { name in person.answer(name, .unavailable) }
        wake.yield()
        let second = await changes.next()
        expectNoDifference(second, Dictionary(uniqueKeysWithValues: zip(permissions, [.unavailable, .denied, .notDetermined, .unavailable])))
    }

    @Test(
        arguments: [(true, nil, .notificationUnavailable(Person().permission("a", service: "one"))), (false, "notify.one", .host(.absent(.notification("notify.one"))))]
            as [(Bool, String?, PrivacyError)]) func aStrictObservationRefusesAMissingNameBeforeRegistering(requiringAll: Bool, name: String?, failure: PrivacyError)
    {
        let registered = Recorded<Set<String>>()
        #expect(throws: failure) {
            try Permission.observe(
                [Person().permission("a", service: "one")], requiringAll: requiringAll, name: { _ in name }, restricted: { _ in false },
                readings: { names, _ throws(HostError) -> AsyncStream<[Permission: Permission.Status]> in
                    registered.append(names)
                    throw .absent(.notification("notify.one"))
                })
        }
        expectNoDifference(registered.elements, name.map { [Set([$0])] } ?? [])
    }

    @Test(arguments: notificationNames) func aNotificationNameFillsExactlyTheLengthItStated(length: Int32, bytes: [UInt8], answered: Int32, name: String?) {
        let read = Permission.notificationName(length: length) { buffer, _ in
            zip(buffer.indices, bytes).forEach { index, byte in buffer[index] = CChar(bitPattern: byte) }
            return answered
        }
        expectNoDifference(read, name)
    }

    // --- [REQUESTS]

    @Test func asksOnceForEachUndecidedPermissionInTheOrderGiven() async {
        let person = Person()
        let permissions = [person.permission("second", answering: .denied), person.permission("refused", .denied), person.permission("held", .granted), person.permission("first")]
        let missing = await person.request(permissions + permissions)
        let repeated = await person.request(permissions)
        expectNoDifference(person.asked, ["second", "first"])
        expectNoDifference(missing, [.denied(permissions[0], to: nil), .denied(permissions[1], to: nil)])
        expectNoDifference(repeated, missing)
    }

    @Test(arguments: [(0, false, ["camera"]), (1, false, []), (1, true, ["camera"]), (nil, false, [])] as [(pid_t?, Bool, [String])]) func anotherProcessIsAskedForOnlyWhereTheCallerSaysSo(
        distance: pid_t?, forResponsibleProcess: Bool, asked: [String]
    ) async {
        let person = Person()
        let camera = person.permission("camera", answering: .denied)
        let missing = await Permission.request(
            [camera], forResponsibleProcess: forResponsibleProcess, caller: 41, responsiblePID: { distance.map { 41 + $0 } }, responsibleName: { distance.map { _ in "Host" } })
        expectNoDifference(person.asked, asked)
        expectNoDifference(missing, [asked.isEmpty ? .notDetermined(camera, to: distance.map { _ in "Host" }) : .denied(camera, to: "Host")])
    }

    @Test func callersOpenOnePromptAtATime() async {
        let person = Person()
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
        batches.forEach { batch in #expect(asked.contains(batch)) }
        expectNoDifference(person.mostPromptsOpen, 1)
    }

    @Test(arguments: [Permission.Status.granted, .notDetermined]) func cancellingAnOpenPromptAsksNothingMoreAndStillReadsEveryAnswer(answer: Permission.Status) async {
        let person = Person()
        let open = person.permission("open", answering: answer) { Task.cancelCurrent() }
        let waiting = person.permission("waiting")
        let missing = await Task { await person.request([open, waiting]) }.value
        expectNoDifference(person.asked, ["open"])
        let unanswered = answer == .granted ? [waiting] : [open, waiting]
        expectNoDifference(missing, unanswered.map { .notDetermined($0, to: nil) })
    }

    // --- [RESETTING]

    @Test(arguments: resets) func aResetNamesOneServiceAndOneApplication(service: String?, application: String, result: Result<[String], Errno>) throws {
        let permission = Person().permission("camera", .denied, service: service)
        switch result {
        case .success(let arguments): expectNoDifference(try permission.resetArguments(for: application), arguments)
        case .failure(let expected):
            let error = try #require(throws: ProcessError.self) { try permission.resetArguments(for: application) }
            expectNoDifference(error[case: \.system], expected)
        }
    }
}
