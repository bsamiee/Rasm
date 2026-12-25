internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Processes
internal import Subprocess
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct InstanceEventCodecTests {
    @Test func mapsWindowServerNotificationsToWindowChanges() {
        let events: [WindowServerEvent] = [.windowCreated(10), .windowMoved(10), .windowResized(10), .windowReordered(10), .windowDestroyed(10)]
        let mapped: [WindowNotification] = events.compactMap { event in WindowNotification.parse(event)?.notification }
        expectNoDifference(mapped, [.created, .moved, .resized, .reordered, .destroyed])
    }

    @Test func encodesTerminationOutcomesConsistently() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
        let decoder = JSONDecoder()
        let terminations: [InstanceState.Termination] = [
            InstanceState.Termination(exit: .statusWithheld(detail: [.memory]), report: .pending), InstanceState.Termination(exit: .unobserved(nil), report: .pending),
            InstanceState.Termination(exit: .exited(.exited(42), detail: []), report: .completed(nil)), InstanceState.Termination(exit: .exited(.signaled(15), detail: []), report: .completed(nil)),
            InstanceState.Termination(exit: .unobserved(.exited(7)), report: .completed(nil)), InstanceState.Termination(exit: .unobserved(.signaled(9)), report: .pending)
        ]
        let decoded = try terminations.map { termination in try decoder.decode([String: JSONValue].self, from: encoder.encode(termination)) }
        expectNoDifference(decoded.count, 6)
        expectNoDifference(decoded.map { fields in fields["_tag"] }, [.string("unread"), .string("unread"), .string("status"), .string("signal"), .string("status"), .string("signal")])
        expectNoDifference(decoded[0]["detail"], .array([.string("memory")]))
        expectNoDifference(decoded[1]["detail"], nil)
        let reasons: [JSONValue?] = decoded.map { fields in
            switch fields["failure"] {
            case .object(let failure): failure["reason"]
            default: nil
            }
        }
        expectNoDifference(reasons, [.string("refused"), .string("absent"), nil, nil, nil, nil])
        expectNoDifference(decoded.map { fields in fields["status"] }, [nil, nil, .integer(42), nil, .integer(7), nil])
        expectNoDifference(decoded.map { fields in fields["signal"] }, [nil, nil, nil, .integer(15), nil, .integer(9)])
    }

    @Test func encodesRecordingKeyFrameFlatWithTaggedMarkers() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let image = try CGImage.drawn(width: 12, height: 8) { context in
            context.setFillColor(.white)
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        }
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let screenshot = Capture(image: image, frame: frame, windows: [101], backingStore: false, document: nil, activation: .foreground, recognized: nil)
        let event = InstanceEvent(instance: process, sequence: 1, at: .testEpoch, change: .announced(text: "Saved", priority: .high))
        let keyFrame = Recording.KeyFrame(at: .testEpoch, changed: CGRect(x: 1, y: 1, width: 4, height: 4), screenshot: screenshot, markers: [.step(index: 0, at: .testEpoch), .event(event)])
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(keyFrame))
        expectNoDifference(fields["width"], .integer(12))
        expectNoDifference(fields["height"], .integer(8))
        expectNoDifference(fields["backingStore"], .bool(false))
        expectNoDifference(fields["cropped"], nil)
        let markers: [JSONValue]? =
            switch fields["markers"] {
            case .array(let markers): markers
            default: nil
            }
        let markerTags: [JSONValue?] = try #require(markers, "Expected markers array").map { marker in
            switch marker {
            case .object(let fields): fields["_tag"]
            default: nil
            }
        }
        expectNoDifference(markerTags, [.string("step"), .string("event")])
    }
}
