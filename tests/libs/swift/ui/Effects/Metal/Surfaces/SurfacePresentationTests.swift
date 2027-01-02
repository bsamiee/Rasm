internal import CoreGraphics
internal import CustomDump
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.gpu) struct SurfacePresentationTests {
    private let device: any MTLDevice
    private let surface: MetalSurfaceView<Int>
    private let frame = EffectFrame(size: CGSize(width: 8, height: 8))

    init() throws {
        device = try GPU.current.device
        surface = MetalSurfaceView(content: MetalSurfaceContent(state: 0, program: .passes { _, _ in [] }, device: device))
        surface.enter(.held)
    }

    @Test(arguments: [(30, 60, 1), (60, 120, 2)] as [(Float, Float, Float)]) func aPausedLinkRestartsAtTheRequestedCadence(minimum: Float, maximum: Float, latency: Float) throws {
        defer { surface.tearDown() }
        let layer = try #require(surface.metalLayer)
        layer.device = device
        let link = CAMetalDisplayLink(metalLayer: layer)
        defer { link.invalidate() }
        link.isPaused = true
        let settings = SurfaceLink.Playback(range: CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: maximum), latency: latency)
        SurfaceLink.refresh(link, with: settings)
        #expect(!link.isPaused)
        let retuned = SurfaceLink.Playback(range: CAFrameRateRange(minimum: minimum, maximum: minimum, preferred: minimum), latency: 3 - latency)
        SurfaceLink.refresh(link, with: retuned)
        expectNoDifference(link.preferredFrameRateRange, retuned.range)
        #expect(link.preferredFrameLatency == retuned.latency)
        SurfaceLink.refresh(link, with: nil)
        #expect(link.isPaused)
        SurfaceLink.refresh(link, with: settings)
        #expect(!link.isPaused)
        expectNoDifference(link.preferredFrameRateRange, settings.range)
        #expect(link.preferredFrameLatency == settings.latency)
    }

    @Test(arguments: [false, true]) func onlyNewerDrawablesCanPresentOrClearThePicture(clears: Bool) {
        var shown: [Int?] = []
        func complete(_ state: Int, at time: Double, generation: UInt64 = 0, clearing: Bool = false) {
            let attempt = SurfaceAttempt(generation: generation, revision: 0, content: 0, begun: 0)
            let picture = SurfacePresentation(state: state, device: device, frame: frame, target: time, presented: time)
            surface.receive(.presented(picture, drawable: state, attempt: attempt, lead: nil, observer: { shown.append($0?.state) }, clears: clearing))
        }
        complete(2, at: 2)
        complete(4, at: 4, generation: 1, clearing: clears)
        complete(9, at: 1, clearing: clears)
        complete(1, at: 1, clearing: clears)
        complete(1, at: 2, clearing: clears)
        complete(2, at: 2, clearing: clears)
        expectNoDifference(shown, [2])
        complete(3, at: 2, clearing: clears)
        expectNoDifference(shown, clears ? [2, nil] : [2, 3])
        surface.enter(.rested)
        #expect(surface.metalLayer == nil)
        let released: [Int?] = clears ? [2, nil] : [2, 3, nil]
        expectNoDifference(shown, released)
        surface.tearDown()
        complete(4, at: 3)
        expectNoDifference(shown, released)
    }

    @Test func attachmentOwnsTheLayerAndItsStatusGeneration() throws {
        let first = try #require(surface.metalLayer)
        var received: [UInt64] = []
        func send(_ generation: UInt64) { surface.receive(.status(.idle, generation: generation, observer: { _ in received.append(generation) })) }
        send(0)
        send(1)
        expectNoDifference(received, [0])
        surface.enter(.held)
        #expect(surface.metalLayer === first)
        surface.enter(.rested)
        surface.enter(.held)
        let second = try #require(surface.metalLayer)
        #expect(first !== second)
        surface.tearDown()
        send(0)
        send(1)
        expectNoDifference(received, [0])
        #expect(surface.metalLayer == nil)
    }
}
