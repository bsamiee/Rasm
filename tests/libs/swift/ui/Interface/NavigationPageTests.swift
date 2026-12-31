internal import CustomDump
internal import Foundation
internal import TestSupport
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

    @Test(arguments: [([2, 1], 2, .init(path: ["a", "b"])), ([0], 0, .init()), ([0, 3], 3, .init(path: ["a", "b"], presentation: "sheet"))] as [([Int], Int, NavigationPlan<String>)])
    func aValueReturnsToTheNearestPageThatTakesItAndClosesThoseAbove(takers: [Int], nearest: Int, plan: NavigationPlan<String>) {
        let routes = NavigationRoutes(NavigationPlan(path: ["a", "b"], presentation: "sheet"))
        let place = NavigationCheckpoint<String>("place")
        var received: [String] = []
        takers.forEach { depth in routes.pages[depth].register(place, by: UUID()) { received.append("\($0) at \(depth)") } }
        routes.sheet?.returnTo(place, value: "color")
        expectNoDifference(received, ["color at \(nearest)"])
        expectNoDifference(routes.plan, plan)
    }

    @Test func oneNameForTwoTypesOfValueIsTwoCheckpoints() {
        let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
        var received: [String] = []
        routes.root.register(NavigationCheckpoint<String>("place"), by: UUID()) { received.append($0) }
        routes.top.register(NavigationCheckpoint<Int>("place"), by: UUID()) { received.append("number \($0)") }
        routes.top.returnTo(NavigationCheckpoint<String>("place"), value: "color")
        expectNoDifference(received, ["color"])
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

    @Test(arguments: [(false, false, false, .checkpointNotFound), (true, false, false, nil), (true, true, false, .locked), (true, true, true, nil)] as [(Bool, Bool, Bool, NavigationError?)])
    func aPageKnowsBeforehandWhetherItCanReturn(isTaken: Bool, isLocked: Bool, ignoringLocks: Bool, refusal: NavigationError?) {
        let routes = NavigationRoutes(NavigationPlan(path: ["form"]))
        let (form, home) = (routes.top, NavigationCheckpoint<Void>("home"))
        routes.root.register(isTaken ? home : NavigationCheckpoint(), by: UUID()) { _ in }
        form.lock(isLocked, by: UUID())
        #expect(form.canReturn(to: home, ignoringLocks: ignoringLocks) == (refusal == nil))
        expectNoDifference(form.returnTo(home, ignoringLocks: ignoringLocks).refusal, refusal)
    }

    @Test(arguments: [0, 1]) func aLockInANestedStackHoldsEachPageBelowIt(depth: Int) {
        let (browser, place) = (Browser(), NavigationCheckpoint<Void>("place"))
        browser.library.pages[depth].register(place, by: UUID()) { _ in }
        browser.billing.attach(to: browser.library.top, by: browser.owner)
        browser.billing.push(42)
        browser.billing.top.lock(true, by: UUID())
        expectNoDifference(browser.billing.top.returnTo(place).refusal, .locked)
        expectNoDifference(browser.library.plan.path, ["album"])
        expectNoDifference(browser.billing.plan.path, [42])
    }

    @Test func returningToThePageUnderANestedStackClosesThePagesOfThatStackAlone() {
        let (browser, place) = (Browser(), NavigationCheckpoint<Void>("place"))
        browser.library.top.register(place, by: UUID()) { _ in }
        browser.billing.attach(to: browser.library.top, by: browser.owner)
        browser.billing.push(42)
        browser.billing.top.returnTo(place)
        expectNoDifference(browser.library.plan.path, ["album"])
        expectNoDifference(browser.billing.plan.path, [])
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

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func openingWaitsForTheNextStackEvenIfTheFirstOneLeaves(detaches: Bool) async throws {
        let browser = Browser()
        let (requested, request) = AsyncStream<Section>.makeStream()
        browser.window.receive(Section.self, by: UUID()) { section in
            (detaches ? browser.library : nil)?.detach(from: browser.owner)
            request.yield(section)
        }
        let origin = detaches ? browser.library.entries[0].page : browser.window
        let route = Task.immediate { try await origin.open(Section.billing, 7, on: HeldClock.stopped) }
        defer { route.cancel() }
        let section = await requested.first { @Sendable _ in true }
        expectNoDifference(section, .billing)
        expectNoDifference(browser.billing.plan.path, [])
        browser.billing.attach(to: browser.window, by: browser.owner)
        try await route.value
        expectNoDifference(browser.billing.plan.path, [7])
        expectNoDifference(browser.library.plan.path, ["album"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [Duration.zero, .seconds(3)]) func aRouteNobodyTakesEndsAtItsLimit(limit: Duration) async {
        let browser = Browser()
        let clock = HeldClock()
        let deadline = clock.now.advanced(by: limit)
        await #expect(throws: NavigationError.unanswered) { try await browser.window.open(7, until: deadline, on: clock) }
        expectNoDifference(clock.now, deadline)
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
