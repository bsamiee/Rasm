internal import CustomDump
internal import Foundation
internal import PropertyBased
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

    @MainActor @Test func stepsMoveThroughPagesAsABrowserMovesThroughItsHistory() async {
        await propertyCheck(
            input: Gen.int(in: -4...4).array(of: 1...20),
            perform: { steps in
                let routes = NavigationRoutes<Int>()
                var (visited, depth) = ([Int](), 0)
                steps.enumerated().forEach { page, step in
                    let result = step == 0 ? routes.push(page) : routes.step(step < 0 ? .back : .forward, by: abs(step))
                    visited = step == 0 ? Array(visited.prefix(depth)) + [page] : visited
                    let next = depth + (step == 0 ? 1 : step)
                    let isReached = (0...visited.count).contains(next)
                    depth = isReached ? next : depth
                    expectNoDifference(result.refusal, isReached ? nil : .historyEnded)
                    expectNoDifference(routes.plan.path, Array(visited.prefix(depth)))
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @MainActor @Test(arguments: [(1, .init(path: ["a", "b"])), (2, .init(path: ["a"])), (3, .init()), (4, .init(path: ["a", "b"], presentation: "sheet"))] as [(Int, NavigationPlan<String>)])
    func aStepBackClosesTheSheetBeforeAnyPage(count: Int, plan: NavigationPlan<String>) {
        let routes = NavigationRoutes(NavigationPlan(path: ["a", "b"], presentation: "sheet"))
        routes.step(.back, by: count)
        expectNoDifference(routes.plan, plan)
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
