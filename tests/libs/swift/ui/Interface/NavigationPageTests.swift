internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Section: Hashable, Sendable {
    case billing
    case profile
}

@MainActor private final class Browser {
    let window = NavigationPage()
    let library = NavigationRoutes(NavigationPlan(path: ["album"]))
    let billing = NavigationRoutes<Int>()
    let owner = UUID()

    init() { library.attach(to: window, by: owner) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct NavigationPageTests {

    // --- [RETURNING]

    @Test func unnamedCheckpointsOfOneTypeEachGetTheirOwnValue() {
        let page = NavigationPage()
        let (fill, stroke) = (NavigationCheckpoint<Int>(), NavigationCheckpoint<Int>())
        var received: [String] = []
        page.register(stroke, by: UUID()) { received.append("stroke \($0)") }
        page.register(fill, by: UUID()) { received.append("fill \($0)") }
        page.returnTo(stroke, value: 1)
        page.returnTo(fill, value: 2)
        expectNoDifference(received, ["stroke 1", "fill 2"])
    }

    @Test func aCheckpointAnswersWithItsNewestHandler() {
        let page = NavigationPage()
        let (number, token) = (NavigationCheckpoint<Int>("place"), UUID())
        var received: [String] = []
        page.register(number, by: token) { received.append("first \($0)") }
        page.register(number, by: token) { received.append("second \($0)") }
        page.returnTo(number, value: 4)
        expectNoDifference(received, ["second 4"])
    }

    @Test func nearestCheckpointOfAValueTakesItAndClosesWhatLiesAboveIt() {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let details = routes.entries[0].page
        var received: [String] = []
        let (number, text) = (NavigationCheckpoint<Int>("place"), NavigationCheckpoint<String>("place"))
        routes.root.register(number, by: UUID()) { received.append("root \($0)") }
        routes.root.register(text, by: UUID()) { received.append("root \($0)") }
        details.register(number, by: UUID()) { received.append("details \($0)") }
        #expect(details.returnTo(number, value: 3).refusal == nil)
        expectNoDifference(routes.plan.path, ["details"])
        #expect(details.returnTo(text, value: "ok").refusal == nil)
        expectNoDifference(routes.plan.path, [])
        expectNoDifference(received, ["details 3", "root ok"])
    }

    @Test func aPageOpenedAgainIsNotThePageThatWasLeft() {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let left = routes.entries[0].page
        let number = NavigationCheckpoint<Int>("place")
        routes.root.register(number, by: UUID()) { _ in }
        #expect(left.returnTo(number, value: 1).refusal == nil)
        routes.step(.forward)
        #expect(left.returnTo(number, value: 2).refusal == .inactive)
        #expect(routes.entries[0].page.canReturn(to: number))
    }

    @Test func releasedCheckpointLeavesTheOneAboveIt() {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        let details = routes.entries[0].page
        let (place, inner) = (NavigationCheckpoint<Int>("place"), UUID())
        var received: [Int] = []
        routes.root.register(place, by: UUID()) { received.append($0) }
        details.register(place, by: inner) { received.append($0 * 10) }
        details.release(inner)
        details.returnTo(place, value: 5)
        expectNoDifference(received, [5])
    }

    @Test func checkpointCanBeReachedOnceItIsRegisteredAndUnlessAPageIsLocked() {
        let routes = NavigationRoutes(NavigationPlan(path: ["form"]))
        let form = routes.entries[0].page
        let home = NavigationCheckpoint<Void>("home")
        #expect(!form.canReturn(to: home))
        routes.root.register(home, by: UUID()) { _ in }
        #expect(form.canReturn(to: home))
        form.lock(true, by: UUID())
        #expect(!form.canReturn(to: home))
        #expect(form.canReturn(to: home, ignoringLocks: true))
    }

    @Test func lockInAStackBelowHoldsEveryPageItStandsOn() throws {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"], presentation: "editor"))
        let editor = try #require(routes.sheet)
        let child = NavigationRoutes(NavigationPlan(path: [42]))
        child.attach(to: editor, by: UUID())
        let page = child.entries[0].page
        let (done, saved) = (NavigationCheckpoint<Void>("done"), NavigationCheckpoint<Void>("saved"))
        routes.root.register(done, by: UUID()) { _ in }
        editor.register(saved, by: UUID()) { _ in }
        page.lock(true, by: UUID())
        #expect(routes.step(.back).refusal == .locked)
        #expect(page.returnTo(done).refusal == .locked)
        #expect(page.returnTo(saved).refusal == .locked)
        expectNoDifference(routes.plan, NavigationPlan(path: ["details"], presentation: "editor"))
        #expect(page.returnTo(saved, ignoringLocks: true).refusal == nil)
        expectNoDifference(child.plan.path, [])
        expectNoDifference(routes.plan.presentation, "editor")
        #expect(editor.returnTo(done).refusal == nil)
        expectNoDifference(routes.plan, NavigationPlan<String>())
    }

    @Test func aStackThatLeftItsWindowIsHeldByNothingInIt() {
        let browser = Browser()
        browser.billing.attach(to: browser.library.entries[0].page, by: browser.owner)
        browser.billing.root.lock(true, by: UUID())
        #expect(browser.library.step(.back).refusal == .locked)
        browser.billing.detach(from: UUID())
        #expect(browser.library.step(.back).refusal == .locked)
        browser.billing.detach(from: browser.owner)
        #expect(browser.library.step(.back).refusal == nil)
    }

    @Test func aStackShownInsideItselfStandsInNoPageOfItsOwn() {
        let (outer, inner) = (NavigationRoutes(NavigationPlan(path: ["a"])), NavigationRoutes(NavigationPlan(path: [1])))
        inner.attach(to: outer.entries[0].page, by: UUID())
        outer.attach(to: inner.entries[0].page, by: UUID())
        #expect(outer.parent == nil)
        #expect(!outer.entries[0].page.isHeld)
        expectNoDifference(inner.entries[0].page.trail.count, 4)
    }

    // --- [OPENING]

    @Test func aPageOpensARouteOfAnotherStackInItsWindow() async throws {
        let browser = Browser()
        browser.billing.attach(to: browser.window, by: browser.owner)
        try await browser.library.entries[0].page.open(7)
        expectNoDifference(browser.billing.plan.path, [7])
        expectNoDifference(browser.library.plan.path, ["album"])
    }

    @Test func theNearestStackOfARouteOpensIt() async throws {
        let browser = Browser()
        let nested = NavigationRoutes<String>()
        nested.attach(to: browser.library.entries[0].page, by: browser.owner)
        try await nested.root.open("track")
        try await browser.window.open("artist")
        expectNoDifference(nested.plan.path, ["track"])
        expectNoDifference(browser.library.plan.path, ["album", "artist"])
    }

    @Test(.timeLimit(.minutes(1))) func aRouteWaitsForTheStackThatTheOneBeforeItShows() async throws {
        let browser = Browser()
        browser.window.receive(Section.self, by: UUID()) { _ in Task { browser.billing.attach(to: browser.window, by: browser.owner) } }
        try await browser.window.open(Section.billing, 7)
        expectNoDifference(browser.billing.plan.path, [7])
    }

    @Test(.timeLimit(.minutes(1))) func aPageGoesOnOpeningAfterItsOwnSectionLeftTheWindow() async throws {
        let browser = Browser()
        browser.window.receive(Section.self, by: UUID()) { _ in
            browser.library.detach(from: browser.owner)
            Task { browser.billing.attach(to: browser.window, by: browser.owner) }
        }
        try await browser.library.entries[0].page.open(Section.billing, 7, waiting: .milliseconds(500))
        expectNoDifference(browser.billing.plan.path, [7])
        expectNoDifference(browser.library.plan.path, ["album"])
    }

    @Test func aRouteNobodyTakesEndsAtItsLimit() async {
        let browser = Browser()
        await #expect(throws: NavigationError.unanswered) { try await browser.window.open(7, waiting: .zero) }
        await #expect(throws: NavigationError.unanswered) { try await browser.window.open(7, waiting: .milliseconds(1)) }
    }

    @Test func aLockedSheetRefusesARouteBelowItAndAnyOtherLeaves() async throws {
        let browser = Browser()
        browser.billing.attach(to: browser.window, by: browser.owner)
        browser.library.present("editor")
        let (editor, token) = (try #require(browser.library.sheet), UUID())
        editor.lock(true, by: token)
        await #expect(throws: NavigationError.locked) { try await editor.open(7) }
        expectNoDifference(browser.library.plan, NavigationPlan(path: ["album"], presentation: "editor"))
        expectNoDifference(browser.billing.plan.path, [])
        editor.release(token)
        try await editor.open(7)
        expectNoDifference(browser.library.plan, NavigationPlan(path: ["album"]))
        expectNoDifference(browser.billing.plan.path, [7])
    }
}
