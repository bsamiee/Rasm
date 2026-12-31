internal import Concurrency
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct RecordingTests {

    // --- [SOURCE]

    private static let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private static let beside = display.offsetBy(dx: display.width, dy: 0)

    private func framing(_ wanted: Set<CGWindowID>, among stack: [(number: CGWindowID, frame: CGRect, onScreen: Bool)], on displays: [CGRect] = [display, beside]) -> Recording.Framing {
        let area = stack.filter { row in wanted.contains(row.number) }.reduce(CGRect.null) { joint, row in joint.union(row.frame) }
        return Recording.Framing(
            wanted, over: area, on: displays,
            among: stack.map { row in InstanceState.Window(owner: 501, number: row.number, frame: row.frame, layer: 0, onScreen: row.onScreen, presented: row.onScreen) })
    }

    @Test(arguments: [([(1, true)], Recording.Framing.application), ([(1, true), (2, true)], .application), ([(2, true), (1, true)], .windows), ([(2, false), (1, true)], .application)])
    func recordsTheApplicationUnlessAnotherOfItsWindowsCoversTheOneAsked(stack: [(CGWindowID, Bool)], expected: Recording.Framing) {
        #expect(framing([1], among: stack.map { number, onScreen in (number, CGRect(x: 100, y: 100, width: 300, height: 200), onScreen) }) == expected)
    }

    @Test func leavesOutAWindowThatShowsBetweenTheOnesAsked() {
        let frames = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 300, y: 0, width: 100, height: 100), CGRect(x: 150, y: 0, width: 100, height: 100)]
        let stack = zip(1..., frames).map { number, frame in (CGWindowID(number), frame, true) }
        #expect(framing([1, 2], among: stack) == .windows)
        #expect(framing([1, 2], among: Array(stack.prefix(2))) == .application)
        #expect(framing([1, 2], among: stack.prefix(2) + [(3, Self.beside, true)]) == .application)
    }

    @Test(arguments: [(CGRect(x: 100, y: 100, width: 300, height: 200), false), (CGRect(x: 900, y: 0, width: 200, height: 100), true), (CGRect(x: 0, y: 2000, width: 200, height: 100), true)])
    func recordsAWindowByItselfWhereNoOneDisplayShowsIt(frame: CGRect, onScreen: Bool) { #expect(framing([1], among: [(1, frame, onScreen)]) == .window(1)) }

    // --- [FRAMES]

    private func selection(keeping kept: [RecordedFrame] = [], markers: [(shown: Date, marker: Recording.KeyFrame.Marker)] = []) -> KeyFrameSelection {
        KeyFrameSelection(
            windows: [1], document: nil, limit: 3, time: RecordingClock(date: .testEpoch, host: { .zero }), viewport: nil, longestSide: nil, context: CIContext(options: [.useSoftwareRenderer: true]),
            kept: kept, markers: markers)
    }

    @Test func aMarkerGoesToTheLastFrameShownBeforeItAndOnlyTheLastFrameIsWhole() throws {
        func date(_ milliseconds: Double) -> Date { Date.testEpoch.addingTimeInterval(milliseconds / 1000) }
        let image = try CGImage.drawn(width: 8, height: 4, fill: .white)
        let kept = [0.0, 20, 30].map { shown in
            RecordedFrame(image: image, at: date(shown), bounds: CGRect(x: 0, y: 0, width: 8, height: 4), changed: CGRect(x: 2, y: 1, width: 4, height: 2))
        }
        let markers = [-1.0, 10, 20, 31].enumerated().map { index, shown in (shown: date(shown), marker: Recording.KeyFrame.Marker.step(index: index, at: date(shown))) }
        let frames = selection(keeping: kept, markers: markers).frames(activation: .foreground)
        expectNoDifference(frames.map(\.markers.count), [2, 1, 1])
        expectNoDifference(frames.map(\.screenshot.frame.width), [4, 4, 8])
        expectNoDifference(frames.map { frame in frame.screenshot.activation != nil }, [true, false, false])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(true, .cancelled), (false, .unanswered)] as [(Bool, AutomationError)]) func aRecordingWithoutAFirstFrameRunsNothing(
        ends: Bool, failure: AutomationError
    ) async {
        let ran = Recorded<String>()
        let seed = selection()
        await #expect(throws: failure) {
            try await Recording.consume(
                into: seed, within: .seconds(2), clock: ends ? HeldClock.stopped : HeldClock(),
                opening: { () async throws(AutomationError) in
                    _ = ends ? nil : await Result(catching: Task.waitForCancellation)
                    return nil
                }, folding: { opened async throws(AutomationError) in opened }, finish: { ran.append("finish") }, register: { _, _ async throws(AutomationError) in ran.append("register") },
                unregister: { _ in ran.append("unregister") }, completed: { (_: Result<Int, AutomationError>) in ran.append("completed") },
                run: { _ async throws(AutomationError) in
                    ran.append("run")
                    return 1
                })
        }
        expectNoDifference(ran.elements, [])
    }
}
