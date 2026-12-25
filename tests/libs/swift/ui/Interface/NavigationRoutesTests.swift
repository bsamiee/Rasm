internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct NavigationRoutesTests {
    enum Place: String, Codable, Sendable {
        case home
        case album
        case track
        case note
    }

    @Test(arguments: [
        (#"{"path":["home","album","track"],"presentation":"note"}"#, [Place.home, .album, .track], Place?.some(.note)), (#"{"path":["home","shelf","track"],"presentation":"note"}"#, [.home], nil),
        (#"{"path":["home","album"],"presentation":"memo"}"#, [.home, .album], nil), (#"{"path":["shelf"]}"#, [], nil)
    ]) func savedPathKeepsThePagesBelowTheFirstOneThatIsGone(json: String, path: [Place], sheet: Place?) throws {
        expectNoDifference(try JSONDecoder().decode(NavigationPlan<Place>.self, from: Data(json.utf8)), NavigationPlan(path: path, presentation: sheet))
    }

    @Test(arguments: [(Place.track, [Place.home, .album], Place?.none), (.note, [.home, .album, .track], nil), (.home, [], nil)]) func deletedPageTakesThePagesOpenedFromIt(
        deleted: Place, path: [Place], sheet: Place?
    ) {
        let saved = NavigationPlan(path: [Place.home, .album, .track], presentation: .note)
        expectNoDifference(saved.keeping { $0 != deleted }, NavigationPlan(path: path, presentation: sheet))
    }

    @MainActor @Test func oneStepGoesBackOverSeveralPagesAndForwardAgain() {
        let routes = NavigationRoutes(NavigationPlan(path: ["a", "b", "c"], presentation: "sheet"))
        #expect(routes.step(.back, by: 2))
        expectNoDifference(routes.plan, NavigationPlan(path: ["a", "b"]))
        #expect(routes.step(.back, by: 2))
        #expect(routes.step(.forward, by: 3))
        expectNoDifference(routes.plan, NavigationPlan(path: ["a", "b", "c"]))
        #expect(!routes.step(.back, by: 4))
        #expect(!routes.step(.forward))
        expectNoDifference(routes.plan, NavigationPlan(path: ["a", "b", "c"]))
    }

    @MainActor @Test func lockedPageStopsAWholeStep() throws {
        let routes = NavigationRoutes(NavigationPlan(path: ["a", "b", "c"]))
        let page = try #require(routes.context(for: routes.entries[1]))
        page.registry.lock(UUID(), at: page.address)
        #expect(!routes.canStep(.back, by: 2))
        #expect(!routes.step(.back, by: 2))
        expectNoDifference(routes.plan.path, ["a", "b", "c"])
        #expect(routes.step(.back))
    }

    @MainActor @Test func checkpointCanBeReachedOnceItIsRegisteredAndUnlessAPageIsLocked() throws {
        let routes = NavigationRoutes(NavigationPlan(path: ["form"]))
        let root = try #require(routes.context())
        let form = try #require(routes.context(for: routes.entries[0]))
        let home = NavigationCheckpoint<Void>("home")
        #expect(!form.canReturn(to: home))
        root.registry.register(home, token: UUID(), context: root) { _ in }
        #expect(form.canReturn(to: home))
        form.registry.lock(UUID(), at: form.address)
        #expect(!form.canReturn(to: home))
        #expect(form.canReturn(to: home, ignoringLocks: true))
    }

    // --- [CHECKPOINTS]

    @MainActor @Test func nearestCheckpointOfAValueTakesItAndClosesWhatLiesAboveIt() throws {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let root = try #require(routes.context())
        let details = try #require(routes.context(for: routes.entries[0]))
        var received: [String] = []
        let (number, text) = (NavigationCheckpoint<Int>("place"), NavigationCheckpoint<String>("place"))
        root.registry.register(number, token: UUID(), context: root) { received.append("root \($0)") }
        root.registry.register(text, token: UUID(), context: root) { received.append("root \($0)") }
        root.registry.register(number, token: UUID(), context: details) { received.append("details \($0)") }
        expectNoDifference(details.returnTo(number, value: 3), .returned)
        expectNoDifference(routes.plan.path, ["details"])
        expectNoDifference(details.returnTo(text, value: "ok"), .returned)
        expectNoDifference(routes.plan.path, [])
        expectNoDifference(received, ["details 3", "root ok"])
        expectNoDifference(details.returnTo(number, value: 4), .checkpointNotFound)
    }

    @MainActor @Test func lockInAStackBelowHoldsEveryPageItStandsOn() throws {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"], presentation: "editor"))
        let root = try #require(routes.context())
        let sheet = try #require(routes.presented)
        let editor = try #require(routes.context(for: sheet, isPresentation: true))
        let child = NavigationRoutes(NavigationPlan(path: [42]))
        child.parent = editor
        let page = try #require(child.context(for: child.entries[0]))
        let (done, saved) = (NavigationCheckpoint<Void>("done"), NavigationCheckpoint<Void>("saved"))
        root.registry.register(done, token: UUID(), context: root) { _ in }
        root.registry.register(saved, token: UUID(), context: editor) { _ in }
        root.registry.lock(UUID(), at: page.address)
        #expect(!routes.canStep(.back))
        expectNoDifference(page.returnTo(done), .blockedByLock)
        expectNoDifference(page.returnTo(saved), .blockedByLock)
        expectNoDifference(routes.plan, NavigationPlan(path: ["details"], presentation: "editor"))
        expectNoDifference(page.returnTo(saved, ignoringLocks: true), .returned)
        expectNoDifference(child.plan.path, [])
        expectNoDifference(routes.plan.presentation, "editor")
        expectNoDifference(editor.returnTo(done), .returned)
        expectNoDifference(routes.plan, NavigationPlan<String>())
    }

    @MainActor @Test func releasedCheckpointLeavesTheOneAboveIt() throws {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let root = try #require(routes.context())
        let details = try #require(routes.context(for: routes.entries[0]))
        let (place, inner) = (NavigationCheckpoint<Int>("place"), UUID())
        var received: [Int] = []
        root.registry.register(place, token: UUID(), context: root) { received.append($0) }
        root.registry.register(place, token: inner, context: details) { received.append($0 * 10) }
        root.registry.release(inner)
        expectNoDifference(details.returnTo(place, value: 5), .returned)
        expectNoDifference(received, [5])
    }

    @MainActor @Test func pathDrawnBeforeASheetOpenedClosesNothing() {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let drawn = routes.entries
        routes.present("editor")
        routes.replacePath([], from: drawn, presenting: nil)
        expectNoDifference(routes.plan, NavigationPlan(path: ["details"], presentation: "editor"))
    }
}
