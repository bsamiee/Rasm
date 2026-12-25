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
