internal import CoreImage
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Imaging

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct ClipPlayerTests {
    private let clip: ClipDecoder
    private let memory = PixelBudget(bytes: 32 << 20)

    init() async throws {
        let queue = try ImagingQueue(device: GPU.current.device)
        let url = try TemporaryFolder.current.url.appending(component: "frames.mov")
        let times = ImageTimeline.frames(at: [.zero, .milliseconds(100), .milliseconds(150), .milliseconds(400)], until: .milliseconds(500))
        try await queue.export(to: url, as: .init(codec: .proRes4444), over: times, width: 128, height: 64) { frame async throws(RenderingError) in
            try await frame.draw(CIImage(color: frame.index.isMultiple(of: 2) ? .black : .white).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 64)))
        }
        clip = try await ClipDecoder(url, using: queue, within: memory)
    }

    @Test func reverseCutsUseTheInsideOfEachBoundaryAndChronologicalMixes() throws {
        let picture = ClipEdit.Channel(.picture)
        let cut = ClipCut(clip, speed: -1)
        let edit = ClipEdit([cut])
        let marks = [0, 100, 350, 400].map { Duration.milliseconds($0) }
        #expect(edit.timeline().times == marks)
        let places = try (marks + [.milliseconds(500), .milliseconds(-1)]).map { time in try edit.source(on: picture, at: time)?.index }
        #expect(places == [3, 2, 1, 0, 3, 0])
        let mixed = ClipEdit([ClipCut(clip, speed: -1, between: .mixed)])
        let middle = try #require(try mixed.source(on: picture, at: .milliseconds(225)))
        #expect(middle.index == 2)
        #expect(middle.look.step == .between(0.5, nil))
        let mark = try #require(try mixed.source(on: picture, at: .milliseconds(350)))
        #expect(mark.index == 2)
        #expect(mark.look.step == .still)
        let motion = try #require(try edit.source(on: .init(.motion), at: .milliseconds(150)))
        #expect(motion.index == 2)
        #expect(motion.look.step == .flowing(from: 3, cut.flow))
        #expect(motion.pace == 4)
        let held = ClipEdit([ClipCut(clip, start: .milliseconds(150), length: .seconds(1), speed: 0), ClipCut(clip, length: .zero)], ending: .hold)
        #expect(try held.source(on: picture, at: .seconds(2))?.index == 2)
        #expect(try held.source(on: .init(.motion), at: .milliseconds(150)) == nil)
    }

    @Test func aBlockedPictureCannotBorrowTheOtherEyeOrMotionAndASecondReaderSurvivesReplacement() async throws {
        let edit = ClipEdit(clip)
        let (player, other) = (ClipPlayer(edit), ClipPlayer(edit))
        let (left, right) = (ClipEdit.Channel(.picture, eye: .left), ClipEdit.Channel(.picture, eye: .right))
        let motion = ClipEdit.Channel(.motion, eye: .left)
        let rightPicture = try await edit.picture(at: .zero, eye: .right)
        #expect(try player.shot(right, at: .zero).shot?.picture.texture === rightPicture.texture)
        let flow = try #require(try edit.source(on: motion, at: .milliseconds(150)))
        let moving = try await flow.shot()
        #expect(try player.shot(motion, at: .milliseconds(150)).shot?.picture.texture === moving.picture.texture)
        let absent = try player.shot(motion, at: .zero)
        #expect(absent.shot == nil && absent.isExact)
        let executor = ManualExecutor()
        let (pending, exporting, leaving) = try await memory.holding(memory.bytes) { () async throws(RenderingError) in
            let first = try player.shot(left, at: .zero)
            let shared = try other.shot(left, at: .zero)
            let exporting = Task(executorPreference: executor) { try await edit.picture(at: .zero, eye: .left) }
            let leaving = Task(executorPreference: executor) { try await edit.picture(at: .zero, eye: .left) }
            executor.runUntilIdle(limit: 2)
            leaving.cancel()
            executor.release()
            let next = try player.shot(left, at: .milliseconds(100))
            let again = try player.shot(left, at: .zero)
            return ([first, shared, next, again], exporting, leaving)
        }
        #expect(pending.allSatisfy { $0.shot == nil && !$0.isExact })
        await #expect(throws: RenderingError.cancelled) { try await leaving.value }
        let exported = try await exporting.value
        #expect(clip.latest(on: left) == nil)
        let shown = try other.shot(left, at: .zero)
        #expect(shown.isExact && shown.shot?.picture.texture === exported.texture)
        #expect(clip.latest(on: left)?.picture.texture === exported.texture)
        #expect(clip.latest(on: right)?.picture.texture === rightPicture.texture)
        #expect(try player.shot(left, at: .zero).shot?.picture.texture === exported.texture)
    }
}
