internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct MenuBarClearanceTests {
    @Test(.timeLimit(.minutes(1))) func menusThatChangeInsideTheFrontAppAreReadAgainWithoutAnEvent() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let source = Display.Configuration(id: 1, bounds: bounds)
        let reads = Recorded<Void>()
        let (changes, change) = ThrowingStream<Void, WindowServerError>.makeStream()
        let updates = MenuBarClearanceMonitor.updates(on: changes, every: .seconds(3), clock: HeldClock()) {
            reads.append(())
            let clearance = MenuBarClearance(displayID: 1, displayBounds: bounds, menuBarHeight: 32, leftOccupiedMaxX: Double(reads.elements.count / 2), rightOccupiedMinX: 900)
            return (sources: [source], values: .success([clearance]))
        }
        let seen = try await updates.prefix(3).reduce(into: []) { seen, areas in seen += areas.map(\.leftOccupiedMaxX) }
        change.finish()
        expectNoDifference(seen, [0, 1, 2])
    }

    @Test(.timeLimit(.minutes(1))) func equalClearancesAreToldAgainOnlyForAnotherDisplayAndNeverForARetiredOne() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let displays = [UUID(), UUID(), UUID()].map { uuid in Display.Configuration(id: 1, bounds: bounds, uuid: uuid) }
        let clearance = MenuBarClearance(displayID: 1, displayBounds: bounds, menuBarHeight: 32, leftOccupiedMaxX: 100, rightOccupiedMinX: 900)
        let script: [(source: Display.Configuration, values: Result<[MenuBarClearance], WindowServerError>)] = [
            (displays[0], .success([clearance])), (displays[0], .success([clearance])), (displays[2], .failure(.unanswered)), (displays[1], .success([clearance]))
        ]
        let reads = Recorded<Void>()
        let (changes, change) = ThrowingStream<Void, WindowServerError>.makeStream()
        let updates = MenuBarClearanceMonitor.updates(
            on: changes, every: .seconds(3), clock: HeldClock(), isCurrent: { display in display != displays[2] },
            read: {
                reads.append(())
                let reading = script[min(reads.elements.count, script.count) - 1]
                return (sources: [reading.source], values: reading.values)
            })
        let deliveries = try await updates.prefix(2).reduce(into: 0) { count, _ in count += 1 }
        change.finish()
        expectNoDifference(deliveries, 2)
        expectNoDifference(reads.elements.count, 4)
    }
}
