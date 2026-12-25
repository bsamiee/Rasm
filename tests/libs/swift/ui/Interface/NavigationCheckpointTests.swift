internal import CustomDump
internal import Foundation
internal import Testing

@testable import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Test func unnamedCheckpointsOfOneTypeEachGetTheirOwnValue() {
    let registry = NavigationCheckpointRegistry()
    let page = NavigationContext(registry: registry, address: [UUID()], isActive: { true }, isCurrent: { true }, unwind: { NavigationUnwind(removed: [], apply: {}) }, unwindChildren: { _ in [] })
    let (fill, stroke) = (NavigationCheckpoint<Int>(), NavigationCheckpoint<Int>())
    var received: [String] = []
    registry.register(stroke, token: UUID(), context: page) { received.append("stroke \($0)") }
    registry.register(fill, token: UUID(), context: page) { received.append("fill \($0)") }
    page.returnTo(stroke, value: 1)
    page.returnTo(fill, value: 2)
    expectNoDifference(received, ["stroke 1", "fill 2"])
}

@MainActor @Test func aCheckpointAnswersWithItsNewestHandler() throws {
    let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
    let details = try #require(routes.context(for: routes.entries[0]))
    let (number, token) = (NavigationCheckpoint<Int>("place"), UUID())
    var received: [String] = []
    details.registry.register(number, token: token, context: details) { received.append("first \($0)") }
    details.registry.register(number, token: token, context: details) { received.append("second \($0)") }
    expectNoDifference(details.returnTo(number, value: 4), .returned)
    expectNoDifference(received, ["second 4"])
}

@MainActor @Test func aPageOpenedAgainIsNotThePageThatWasLeft() throws {
    let routes = NavigationRoutes(NavigationPlan(path: ["details"]))
    let root = try #require(routes.context())
    let left = try #require(routes.context(for: routes.entries[0]))
    let number = NavigationCheckpoint<Int>("place")
    root.registry.register(number, token: UUID(), context: root) { _ in }
    expectNoDifference(left.returnTo(number, value: 1), .returned)
    #expect(routes.step(.forward))
    let opened = try #require(routes.context(for: routes.entries[0]))
    expectNoDifference(left.returnTo(number, value: 2), .checkpointNotFound)
    #expect(opened.canReturn(to: number))
}
