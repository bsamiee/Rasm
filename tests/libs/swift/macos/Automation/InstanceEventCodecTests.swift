internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Processes
internal import Subprocess
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private func unread(_ reason: String) -> String { #""_tag":"unread","failure":{"_tag":"AutomationError","message":"\#(reason)","reason":"\#(reason)","values":[]}"# }

private let changes: [(change: InstanceEvent.Change, written: String)] = [
    (.hidden(hidden: true), #"{"_tag":"hidden","hidden":true}"#), (.started(identifier: nil, name: "Finder", url: nil), #"{"_tag":"started","name":"Finder"}"#),
    (.status(status: .launching), #"{"_tag":"status","status":{"_tag":"launching"}}"#),
    (.status(status: .unresponsive(thread: .sleeping, source: .accessibility)), #"{"_tag":"status","status":{"_tag":"unresponsive","source":"accessibility","thread":"sleeping"}}"#)
]

private let terminations: [(exit: ProcessExit, report: InstanceState.Termination.Report, written: String)] = [
    (.exited(.exited(42), detail: []), .completed(nil), #"{"_tag":"status","status":42}"#), (.unobserved(.exited(7)), .completed(nil), #"{"_tag":"status","status":7}"#),
    (.exited(.signaled(15), detail: [.memory]), .completed(nil), #"{"_tag":"signal","detail":["memory"],"signal":15}"#),
    (.unobserved(.signaled(9)), .pending, #"{"_tag":"signal","reportPending":true,"signal":9}"#),
    (.statusWithheld(detail: [.memory]), .pending, #"{\#(unread("refused")),"detail":["memory"],"reportPending":true}"#), (.unobserved(nil), .completed(nil), #"{\#(unread("absent"))}"#)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct InstanceEventCodecTests {
    @Test(arguments: changes) func writesAChangeWithoutTheFieldsItLacks(change: InstanceEvent.Change, written: String) throws {
        expectNoDifference(try JSONValue(encoding: change), try JSONDecoder().decode(JSONValue.self, from: Data(written.utf8)))
    }

    @Test(arguments: terminations) func writesHowAProcessEnded(exit: ProcessExit, report: InstanceState.Termination.Report, written: String) throws {
        let termination = InstanceState.Termination(exit: exit, report: report)
        expectNoDifference(try JSONValue(encoding: termination), try JSONDecoder().decode(JSONValue.self, from: Data(written.utf8)))
    }

    @Test func writesAKeyFrameFlatWithItsMarkersTagged() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let image = try CGImage.drawn(width: 12, height: 8, fill: .white)
        let screenshot = Capture(image: image, frame: CGRect(x: 0, y: 0, width: 12, height: 8), windows: [101], backingStore: false, document: nil, activation: .foreground, recognized: nil)
        let event = InstanceEvent(instance: process, sequence: 1, at: .testEpoch, change: .hidden(hidden: true))
        let frame = Recording.KeyFrame(at: .testEpoch, changed: nil, screenshot: screenshot, markers: [.step(index: 0, at: .testEpoch), .event(event)])
        let fields = try JSONValue(encoding: frame)
        expectNoDifference([fields["width"], fields["height"], fields["backingStore"], fields["cropped"]], [.integer(12), .integer(8), .bool(false), nil])
        expectNoDifference(fields["markers"]?.array?.map { marker in marker["_tag"] }, [.string("step"), .string("event")])
    }
}
