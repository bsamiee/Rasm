internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Result {
    var refusal: Failure? {
        switch self {
        case .success: nil
        case .failure(let failure): failure
        }
    }
}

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
        #expect(routes.step(.back, by: 2).refusal == nil)
        expectNoDifference(routes.plan, NavigationPlan(path: ["a", "b"]))
        #expect(routes.step(.back, by: 2).refusal == nil)
        #expect(routes.step(.forward, by: 3).refusal == nil)
        expectNoDifference(routes.plan, NavigationPlan(path: ["a", "b", "c"]))
        #expect(routes.step(.back, by: 4).refusal == .historyEnded)
        #expect(routes.step(.forward).refusal == .historyEnded)
        expectNoDifference(routes.plan, NavigationPlan(path: ["a", "b", "c"]))
    }

    @MainActor @Test func lockedPageStopsAWholeStep() {
        let routes = NavigationRoutes(NavigationPlan(path: ["a", "b", "c"]))
        routes.entries[1].page.lock(true, by: UUID())
        #expect(!routes.canStep(.back, by: 2))
        #expect(routes.step(.back, by: 2).refusal == .locked)
        expectNoDifference(routes.plan.path, ["a", "b", "c"])
        #expect(routes.step(.back).refusal == nil)
    }

    @MainActor @Test func routeThatIsASheetOpensAsOne() {
        let routes = NavigationRoutes<String>(presents: { $0 == "settings" })
        routes.show("album")
        routes.show("settings")
        expectNoDifference(routes.plan, NavigationPlan(path: ["album"], presentation: "settings"))
    }

    @MainActor @Test func pathDrawnBeforeASheetOpenedClosesNothing() {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let drawn = routes.entries
        routes.present("editor")
        routes.replacePath([], from: drawn, presenting: nil)
        expectNoDifference(routes.plan, NavigationPlan(path: ["details"], presentation: "editor"))
    }
}
