internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreMedia
internal import CoreVideo
internal import CustomDump
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Automation
@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct RecordingTests {
    private static let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private static let beside = display.offsetBy(dx: display.width, dy: 0)

    // --- [SOURCE]

    @Test(arguments: [([(1, true)], Recording.Framing.application), ([(1, true), (2, true)], .application), ([(2, true), (1, true)], .windows), ([(2, false), (1, true)], .application)])
    func recordsTheApplicationUnlessAnotherOfItsWindowsCoversTheOneAsked(stack: [(CGWindowID, Bool)], expected: Recording.Framing) {
        #expect(framing([1], among: stack.map { number, onScreen in (number, CGRect(x: 100, y: 100, width: 300, height: 200), onScreen) }) == expected)
    }

    @Test func leavesOutAWindowThatShowsBetweenTheOnesAsked() {
        let frames = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 300, y: 0, width: 100, height: 100), CGRect(x: 150, y: 0, width: 100, height: 100)]
        let stack = frames.enumerated().map { offset, frame in (CGWindowID(offset + 1), frame, true) }
        #expect(framing([1, 2], among: stack) == .windows)
        #expect(framing([1, 2], among: Array(stack.prefix(2))) == .application)
        #expect(framing([1, 2], among: stack.prefix(2) + [(3, Self.beside, true)]) == .application)
    }

    @Test(arguments: [(CGRect(x: 100, y: 100, width: 300, height: 200), false), (CGRect(x: 900, y: 0, width: 200, height: 100), true), (CGRect(x: 0, y: 2000, width: 200, height: 100), true)])
    func recordsAWindowByItselfWhereNoOneDisplayShowsIt(frame: CGRect, onScreen: Bool) { #expect(framing([1], among: [(1, frame, onScreen)]) == .window(1)) }

    private func framing(_ wanted: Set<CGWindowID>, among stack: [(number: CGWindowID, frame: CGRect, onScreen: Bool)]) -> Recording.Framing {
        let area = stack.filter { row in wanted.contains(row.number) }.reduce(CGRect.null) { joint, row in joint.union(row.frame) }
        return Recording.Framing(
            wanted, over: area, on: [Self.display, Self.beside],
            among: stack.map { row in InstanceState.Window(owner: 501, number: row.number, frame: row.frame, layer: 0, onScreen: row.onScreen, presented: row.onScreen) })
    }

    // --- [FRAMES]

    @Test(
        arguments: [
            (.skip, nil, .unanswered, .failure(.unanswered), 0), (.run, nil, .unanswered, .success(9), 1), (.run, nil, .cancelled, .failure(.cancelled), 0),
            (.run, .success(7), .unanswered, .success(7), 0), (.run, .failure(.refused), .unanswered, .failure(.aggregate([.refused, .unanswered])), 0)
        ] as [(Recording.Unrecorded, Result<Int, AutomationError>?, AutomationError, Result<Int, AutomationError>, Int)]) func aMissingRecordingNeverRepeatsAnAttemptOrHidesRestorationFailure(
            policy: Recording.Unrecorded, attempted: Result<Int, AutomationError>?, failure: AutomationError, expected: Result<Int, AutomationError>, runs: Int
        ) async
    {
        await confirmation(expectedCount: runs) { ran in
            let result = await Recording.result(.failure(failure), restored: .noChangeSeen, attempted: attempted, unrecorded: policy) { _ async throws(AutomationError) in
                ran()
                return 9
            }
            expectNoDifference(result.value, expected)
            expectNoDifference(result.frames.map(\.count), .failure(failure))
            expectNoDifference(result.restored, .noChangeSeen)
        }
    }

    @Test func aMarkerGoesToTheLastFrameShownBeforeItAndOnlyTheLastFrameIsWhole() throws {
        func date(_ milliseconds: Double) -> Date { Date.testEpoch.addingTimeInterval(milliseconds / 1000) }
        let image = try CGImage.drawn(width: 8, height: 4, fill: .white)
        let kept = [0.0, 20, 30].map { shown in RecordedFrame(image: image, at: date(shown), bounds: CGRect(x: 0, y: 0, width: 8, height: 4), changed: CGRect(x: 2, y: 1, width: 4, height: 2)) }
        let markers = [-1.0, 10, 20, 31].enumerated().map { index, shown in (shown: date(shown), marker: Recording.KeyFrame.Marker.step(index: index, at: date(shown))) }
        let frames = selection(keeping: kept, markers: markers).frames(activation: .foreground)
        expectNoDifference(frames.map { $0.markers.map(\.at) }, [[date(-1), date(10)], [date(20)], [date(31)]])
        let crop = CGRect(x: 2, y: 1, width: 4, height: 2)
        expectNoDifference(frames.map(\.screenshot.frame), [crop, crop, CGRect(x: 0, y: 0, width: 8, height: 4)])
        expectNoDifference(frames.map(\.screenshot.activation), [.foreground, nil, nil])
    }

    @Test(
        arguments: [
            (1, [30], [CGRect(x: 10, y: 20, width: 4, height: 1)]), (2, [0, 30], [nil, CGRect(x: 10, y: 20, width: 4, height: 1)]),
            (3, [0, 20, 30], [nil, CGRect(x: 10, y: 20, width: 2, height: 1), CGRect(x: 13, y: 20, width: 1, height: 1)])
        ] as [(Int, [Int], [CGRect?])]) func aDiscardedFramePassesItsDamageToTheNextPicture(limit: Int, times: [Int], changed: [CGRect?]) async throws
    {
        let now = Mutex<CMTime>(.zero)
        let seed = selection(limit: limit, host: { now.withLock(\.self) })
        let sample = try frame(using: seed.context)
        #expect(sample.image().extent == CGRect(x: 2, y: 1, width: 4, height: 2))
        var selected = try await seed.opening(with: sample)
        try await [(10, 10), (20, 11), (30, 13)].async.forEach { time, x in
            now.withLock { $0 = CMTime(value: Int64(time), timescale: 1000) }
            try await selected.take(.init(frame: sample, changed: CGRect(x: x, y: 20, width: 1, height: 1), isSettled: time != 30))
        }
        try await selected.settle()
        let frames = selected.frames(activation: nil)
        expectNoDifference(frames.map(\.at), times.map { Date.testEpoch + Double($0) / 1000 })
        expectNoDifference(frames.map(\.changed), changed)
        let last = try #require(frames.last?.screenshot)
        #expect(last.frame == CGRect(x: 10, y: 20, width: 4, height: 2))
        let pixels = try Raster(last.image)
        #expect(pixels.width == 4)
        #expect(pixels.height == 2)
        expectNoDifference(pixels.values, Array(repeating: SIMD4<UInt8>(repeating: 255), count: 8))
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

    private func frame(using context: CIContext) throws -> StreamedWindowFrame {
        var buffer: CVPixelBuffer?
        try #require(unsafe CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        let source = try #require(buffer)
        let content = CGRect(x: 2, y: 1, width: 4, height: 2)
        let foreground = CIImage(color: .white).cropped(to: content)
        context.render(foreground.composited(over: CIImage(color: .black)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4)), to: source)
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: source, formatDescription: CMVideoFormatDescription(imageBuffer: source), sampleTiming: timing)
        let fields: [SCStreamFrameInfo: Any] = [.status: SCFrameStatus.complete.rawValue, .contentRect: NSValue(rect: content), .scaleFactor: 1]
        fields.forEach { key, value in sample.sampleAttachments[0][.init(rawValue: key.rawValue as CFString)] = value }
        return try StreamedWindowFrame(sample, info: #require(ScreenFrameInfo(sample)), scope: .region(CGRect(x: 10, y: 20, width: 4, height: 2)))
    }

    private func selection(
        keeping kept: [RecordedFrame] = [], markers: [(shown: Date, marker: Recording.KeyFrame.Marker)] = [], limit: Int = 3, host: @escaping @Sendable () -> CMTime = { .zero }
    ) -> KeyFrameSelection {
        KeyFrameSelection(
            windows: [1], document: nil, limit: limit, time: RecordingClock(date: .testEpoch, host: host), viewport: nil, longestSide: nil, context: CIContext(options: [.useSoftwareRenderer: true]),
            kept: kept, markers: markers)
    }
}
