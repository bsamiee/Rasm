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
}
