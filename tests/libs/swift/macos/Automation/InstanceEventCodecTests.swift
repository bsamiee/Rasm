import CoreGraphics
import CustomDump
import Encoding
import Foundation
import Processes
import Testing
import WindowServer

@testable import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct InstanceEventCodecTests {
    @Test
    func mapsWindowServerNotificationsToWindowChanges() {
        let notifications: [WindowServerNotification] = [
            .windowCreated,
            .windowMoved,
            .windowResized,
            .windowOrdered,
            .windowDestroyed,
        ]
        let mapped = notifications.compactMap(InstanceEvent.WindowNotification.init(_:))
        expectNoDifference(mapped, [.created, .moved, .resized, .ordered, .destroyed])
    }

    @Test
    func encodesWindowMovedEventByTagAndChangeName() throws {
        let row = InstanceState.Window(
            owner: 501,
            number: 43,
            frame: CGRect(x: 10, y: 30, width: 800, height: 600),
            layer: 0,
            onScreen: true,
        )
        let data = try JSONEncoder().encode(InstanceEvent.Change.window(change: .moved, window: row))
        guard case .object(let fields) = try JSONDecoder().decode(JSONValue.self, from: data) else {
            Issue.record("Expected JSON object")
            return
        }
        expectNoDifference(fields["_tag"], .string("window"))
        expectNoDifference(fields["change"], .string("moved"))
    }

    @Test
    func encodesTerminationOutcomesConsistently() throws {
        let encoder = JSONLines.encoder(sortedKeys: true)
        let decoder = JSONDecoder()
        let terminations: [InstanceState.Termination] = [
            InstanceState.Termination(exit: .exited(.code(0), detail: []), report: nil),
            InstanceState.Termination(exit: .statusWithheld(detail: [.memory]), report: nil),
            InstanceState.Termination(exit: .unobserved(nil), report: nil),
        ]
        let decoded = try terminations.map { termination in
            try decoder.decode(JSONValue.self, from: encoder.encode(termination))
        }
        let tags = decoded.compactMap { entry -> JSONValue? in
            guard case .object(let fields) = entry else { return nil }
            return fields["_tag"]
        }
        expectNoDifference(tags, [.string("exited"), .string("statusWithheld"), .string("unobserved")])
    }
}
