internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Processes
internal import Synchronization
internal import Testing

@testable internal import Privacy

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Person: Sendable {
    private let state = Mutex<(answers: [String: Permission.Status], asked: [String], open: Int, mostOpen: Int)>(([:], [], 0, 0))

    var asked: [String] { state.withLock { state in state.asked } }
    var mostPromptsOpen: Int { state.withLock { state in state.mostOpen } }

    func permission(_ name: String, _ status: Permission.Status = .notDetermined, answering answer: Permission.Status = .granted) -> Permission {
        state.withLock { state in state.answers[name] = status }
        return Permission(name, title: "Tests", pane: "Tests") {
            self.state.withLock { state in state.answers[name] ?? .notDetermined }
        } request: {
            self.state.withLock { state in
                state.asked.append(name)
                state.open += 1
                state.mostOpen = max(state.mostOpen, state.open)
            }
            await Task.yield()
            self.state.withLock { state in (state.answers[name], state.open) = (answer, state.open - 1) }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct PermissionTests {
    @Test func asksOnceForWhatNobodyDecidedInTheOrderGiven() async {
        let person = Person()
        let permissions = [person.permission("second", answering: .denied), person.permission("refused", .denied), person.permission("held", .granted), person.permission("first")]
        let missing = await Permission.request(permissions + permissions, forResponsibleProcess: true)
        expectNoDifference(person.asked, ["second", "first"])
        expectNoDifference(missing.compactMap { error in error[case: \.denied]?.0.id }, ["second", "refused"])
        await Permission.request(permissions, forResponsibleProcess: true)
        expectNoDifference(person.asked, ["second", "first"])
    }

    @Test func opensOnePromptAtATimeForAllItsCallers() async {
        let person = Person()
        await withDiscardingTaskGroup { group in
            (0..<4).forEach { caller in
                let permissions = (0..<3).map { index in person.permission("\(caller).\(index)") }
                group.addTask { await Permission.request(permissions, forResponsibleProcess: true) }
            }
        }
        expectNoDifference(person.asked.count, 12)
        expectNoDifference(person.mostPromptsOpen, 1)
    }

    @Test func offersARequestWhereverMacOSTakesOne() {
        expectNoDifference(Permission.all.filter { permission in !permission.isRequestable }, [.appleEvents, .fullDiskAccess, .networkVolumes, .removableVolumes])
    }

    @Test func tellsAccessToOneApplicationFromAccessToAll() {
        expectNoDifference(Set([Permission.accessibility, .accessibility(of: ["a", "b"]), .accessibility(of: ["b", "a"]), .accessibility(of: ["a"])]).count, 3)
    }

    @Test(arguments: [(true, .denied, .notDetermined), (false, .denied, .denied), (false, .granted, .notDetermined)] as [(Bool, Permission.Status, Permission.Status)])
    func asksAboutANamedApplicationAfterARefusalForAll(isNamed: Bool, stored: Permission.Status, status: Permission.Status) {
        expectNoDifference(Permission.accessibilityStatus(isTrusted: false, isNamed: isNamed, stored: stored), status)
    }

    @Test func resetsOneApplicationAndNeverAll() throws {
        let known = Permission("tests", title: "Tests", pane: "Tests", service: "kTCCServiceTests") { .denied }
        expectNoDifference(try known.resetArguments(for: "com.example.app"), ["reset", "Tests", "com.example.app"])
        #expect(throws: ProcessError.self) { try known.resetArguments(for: "") }
        #expect(throws: ProcessError.self) { try Permission("own", title: "Tests", pane: "Tests") { .denied }.resetArguments(for: "com.example.app") }
    }

    @Test func namesTheListOfSystemSettingsAPersonLooksFor() throws {
        let person = Person()
        let suggestion = try #require(person.permission("camera", .denied).missing?.recoverySuggestion)
        #expect(suggestion.contains("Tests") && !suggestion.contains("camera") && !suggestion.contains("x-apple"))
    }
}
