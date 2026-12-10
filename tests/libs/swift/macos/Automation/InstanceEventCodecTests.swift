import CoreGraphics
import CustomDump
import Encoding
import Foundation
import Processes
import TestSupport
import Testing
import WindowServer

@testable import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct InstanceEventCodecTests {
    @Test
    func mapsWindowServerNotificationsToWindowChanges() {
        let events: [WindowServerEvent] = [
            .windowCreated(10),
            .windowMoved(10),
            .windowResized(10),
            .windowReordered(10),
            .windowDestroyed(10),
        ]
        let mapped: [WindowNotification] = events.compactMap(WindowNotification.init(_:))
        expectNoDifference(mapped, [.created, .moved, .resized, .reordered, .destroyed])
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
            InstanceState.Termination(exit: .statusWithheld(detail: [.memory]), report: nil),
            InstanceState.Termination(exit: .unobserved(nil), report: nil),
        ]
        let decoded: [[String: JSONValue]] = try terminations.compactMap { termination in
            guard case .object(let fields) = try decoder.decode(JSONValue.self, from: encoder.encode(termination)) else { return nil }
            return fields
        }
        expectNoDifference(decoded.count, 2)
        expectNoDifference(decoded.map { fields in fields["_tag"] }, [.string("unread"), .string("unread")])
        expectNoDifference(decoded[0]["detail"], .array([.string("memory")]))
        expectNoDifference(decoded[1]["detail"], nil)
        let reasons: [JSONValue?] = decoded.map { fields in
            guard case .object(let failure)? = fields["failure"] else { return nil }
            return failure["reason"]
        }
        expectNoDifference(reasons, [.string("refused"), .string("absent")])
    }

    @Test
    func encodesRecordingKeyFrameFlatWithTaggedMarkers() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let image = try OffscreenCanvas.makeImage(OffscreenCanvas.Spec(preset: .tile256)) { context in
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }
        let screenshot = Capture(
            image: image,
            frame: CGRect(x: 0, y: 0, width: 256, height: 256),
            windows: [101],
            backingStore: false,
            document: nil,
            activation: .foreground,
            recognized: nil,
        )
        let event = InstanceEvent(instance: process, sequence: 1, at: .testEpoch, change: .announced(text: "Saved", priority: .high))
        let keyFrame = Recording.KeyFrame(
            at: .testEpoch,
            changed: CGRect(x: 1, y: 1, width: 4, height: 4),
            screenshot: screenshot,
            markers: [.step(index: 0, at: .testEpoch), .event(event)],
        )
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONLines.encoder(sortedKeys: true).encode(keyFrame))
        guard case .object(let fields) = encoded else {
            Issue.record("Expected JSON object for key frame")
            return
        }
        expectNoDifference(fields["width"], .integer(256))
        expectNoDifference(fields["height"], .integer(256))
        expectNoDifference(fields["backingStore"], .bool(false))
        expectNoDifference(fields["cropped"], nil)
        guard case .array(let markers)? = fields["markers"] else {
            Issue.record("Expected markers array")
            return
        }
        let markerTags: [JSONValue?] = markers.map { marker in
            guard case .object(let map) = marker else { return nil }
            return map["_tag"]
        }
        expectNoDifference(markerTags, [.string("step"), .string("event")])
    }
}
