internal import AsyncAlgorithms
internal import Fixtures
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import MetalFX
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let temporal = Scoped<GPU>.gpu("MetalFX temporal scaling", isMet: { MTLFXTemporalScalerDescriptor.supportsMetal4FX($0) })

private struct Scene: Sendable {
    static let side = 64
    static let limit = Duration.milliseconds(500)

    let ring: FrameRing
    let camera: Camera
    let depth: any MTLTexture
    let still: any MTLTexture
    let upscaler: TemporalUpscaler

    init(upscaler: TemporalUpscaler = TemporalUpscaler()) throws {
        self.upscaler = upscaler
        let device = try GPU.current.device
        ring = try FrameRing.alone(on: device, limit: Self.limit)
        camera = try #require(Camera(clipFromScene: simd_float4x4(rows: [SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, -1.001, -0.1), SIMD4(0, 0, -1, 0)])))
        depth = try device.texture(.depth32Float, Self.side, Self.side, usage: [.shaderRead, .renderTarget], storage: .private)
        still = try device.texture(.rg16, Self.side, Self.side) { _, _ in .zero }
    }

    func rendered(_ color: any MTLTexture, motion: (any MTLTexture)? = nil, at time: Double) -> RenderedFrame {
        RenderedFrame(color: color, depth: depth, motion: motion ?? still, from: camera, at: time)
    }

    func send(_ side: Int, _ pass: (any MTLTexture) -> Pass) async throws -> (command: GPUSubmission, picture: any MTLTexture) {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = depth
        (descriptor.depthAttachment.loadAction, descriptor.depthAttachment.storeAction, descriptor.depthAttachment.clearDepth) = (.clear, .store, 1)
        let output = try ring.device.output(.rgba16, side, side, storage: .private)
        let picture = try ring.device.output(.rgba16, side, side)
        let passes = [Pass.render(descriptor: descriptor, label: "Depth"), pass(output), Pass.copy(from: output, to: picture)]
        return (try await ring.submit { graph throws(RenderingError) in try graph.encode(passes) }, picture)
    }

    func board(_ phase: Int, at time: Double, after previous: Double?, side: Int = 2 * Self.side) async throws -> (command: GPUSubmission, picture: any MTLTexture) {
        let color = try ring.device.texture(.rgba16, Self.side, Self.side) { x, y in
            let level = Float16((x + y + phase) % 2)
            return SIMD4(level, level, level, 1)
        }
        return try await send(side) { output in .upscale(TemporalUpscaler.Frame(rendered(color, at: time), into: output, previousTime: previous), using: upscaler) }
    }
}

private func meanDifference(_ first: [Float], _ second: [Float]) throws -> Float {
    try #require(first.count == second.count)
    return zip(first, second).reduce(0) { total, pair in total + abs(pair.0 - pair.1) } / Float(first.count)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.serialized) struct MetalFXTests {
    enum Restart: CaseIterable {
        case reset
        case anotherSize
        case anotherQueue
        case cut
        case fault
    }

    private static func shown(_ frame: (command: GPUSubmission, picture: any MTLTexture)) async throws -> [Float] {
        _ = try await frame.command.completion()
        let pixels = try frame.picture.raster(.rgba16).values
        try #require(pixels.allSatisfy { pixel in pixel.isFinite }, "A pixel holds no number")
        return pixels.map { pixel in Float(pixel.x) }
    }

    // --- [UPSCALER]

    @Test(temporal) func aFrameThatCouldNotBeMadeLeavesTheHistoryAsItWas() async throws {
        let (scene, whole) = (try Scene(), try Scene())
        func next(_ phase: Int, at time: Double, after previous: Double?) async throws -> [Float] {
            let frame = try await Self.shown(scene.board(phase, at: time, after: previous))
            let apart = try await meanDifference(frame, Self.shown(whole.board(phase, at: time, after: previous)))
            #expect(apart < 0.001)
            return frame
        }
        let first = try await next(0, at: 1, after: nil)
        await #expect(throws: AllocationError.texture(.rgba16Float, width: 0, height: 0)) { try await scene.board(1, at: 2, after: 1, side: 0) }
        _ = try await next(1, at: 2, after: 1)
        let third = try await next(0, at: 3, after: 2)
        #expect(try meanDifference(first, third) > 0.01)
    }

    @Test(temporal) func aPictureOnlyTheGPUCanReadIsNoAnswer() async throws {
        let scene = try Scene()
        let command = try await scene.ring.submit { _ in }
        let picture = try scene.ring.device.output(.rgba16, 4, 4, storage: .private)
        await #expect(throws: AllocationError.unreadable(.rgba16Float, as: .rgba16Float, storage: .private)) { try await Self.shown((command, picture)) }
    }

    @Test(temporal, arguments: Restart.allCases) func aFrameWithoutItsHistoryEqualsAFirstFrame(_ restart: Restart) async throws {
        let scene = try Scene()
        func replay(on next: Scene, side: Int = 2 * Scene.side, after previous: Double? = 1, interrupt: () async throws -> Void = {}) async throws {
            let first = try await Self.shown(Scene().board(1, at: 2, after: nil, side: side))
            _ = try await Self.shown(scene.board(0, at: 1, after: nil))
            try await interrupt()
            let restarted = try await Self.shown(next.board(1, at: 2, after: previous, side: side))
            #expect(try meanDifference(first, restarted) < 0.001, "The frame shows what came before it")
        }
        switch restart {
        case .reset: try await replay(on: scene) { scene.upscaler.reset() }
        case .fault: try await replay(on: scene) { try await scene.ring.faulted(after: Scene.limit) }
        case .anotherSize: try await replay(on: scene, side: 3 * Scene.side / 2)
        case .anotherQueue: try await replay(on: Scene(upscaler: scene.upscaler))
        case .cut: try await replay(on: scene, after: nil)
        }
        return
    }

    @Test(temporal) func framesSentAtOnceShowWhatFramesAwaitedInTurnShow() async throws {
        let (together, inTurn) = (try Scene(), try Scene())
        let frames = try await Array(
            (0..<3).async.map { index in
                let (time, previous) = (Double(index), index == 0 ? nil : Double(index - 1))
                let sent = try await together.board(index, at: time, after: previous)
                return (sent: sent, expected: try await Self.shown(inTurn.board(index, at: time, after: previous)))
            })
        let differences = try await Array(frames.async.map { frame in try meanDifference(await Self.shown(frame.sent), frame.expected) })
        #expect(differences.allSatisfy { $0 < 0.001 })
    }

    // --- [DENOISER]

    @Test(.gpu("MetalFX denoising", isMet: { MTLFXTemporalDenoisedScalerDescriptor.supportsMetal4FX($0) })) func aDenoiserHalvesTheNoiseOfAGrayWall() async throws {
        let scene = try Scene()
        let device = scene.ring.device
        let denoiser = TemporalDenoiser()
        let side = Scene.side
        let white = try device.texture(.rgba16, side, side) { _, _ in .one }
        let dark = try device.texture(.rgba16, side, side) { _, _ in SIMD4(0.04, 0.04, 0.04, 1) }
        let facing = try device.texture(.rgba16, side, side) { _, _ in SIMD4(0, 0, 1, 0) }
        let rough = try device.texture(.r16, side, side) { _, _ in 1 }
        var generator = SeededGenerator(seed: 1)
        let errors: (noisy: Float, denoised: Float) = try await (0..<8).async.reduce((0, 1)) { _, index in
            let noise = Raster(width: side, height: side) { _, _ in Float16.random(in: 0.25...0.75, using: &generator) }
            let color = try device.texture(.rgba16, noise.map { SIMD4(SIMD3(repeating: $0), 1) })
            let frame = try await scene.send(2 * side) { output in
                .denoise(
                    TemporalDenoiser.Frame(
                        scene.rendered(color, at: Double(index)), diffuseAlbedo: white, specularAlbedo: dark, normal: facing, roughness: rough, into: output,
                        previousTime: index == 0 ? nil : Double(index - 1)), using: denoiser)
            }
            let shown = try await Self.shown(frame)
            let noisy = noise.values.reduce(Float.zero) { sum, level in sum + abs(Float(level) - 0.5) }
            let denoised = shown.reduce(Float.zero) { sum, level in sum + abs(level - 0.5) }
            return (noisy / Float(noise.values.count), denoised / Float(shown.count))
        }
        #expect(errors.denoised < errors.noisy / 2)
    }

    // --- [INTERPOLATOR]

    @Test(.gpu("MetalFX frame interpolation", isMet: { MTLFXFrameInterpolatorDescriptor.supportsMetal4FX($0) })) func aFrameBetweenTwoShowsAMovingSquareBetweenItsPlaces() async throws {
        let side = Scene.side
        let scene = try Scene()
        let device = scene.ring.device
        let interpolator = FrameInterpolator()
        let (step, edge) = (side / 8, side / 4)
        let top = (side - edge) / 2
        let squares = try stride(from: 0, through: side / 2, by: step).map { left in
            try device.texture(.rgba16, side, side) { x, y in (left..<(left + edge)).contains(x) && (top..<(top + edge)).contains(y) ? SIMD4<Float16>.one : SIMD4<Float16>(0, 0, 0, 1) }
        }
        let motion = try device.texture(.rg16, side, side) { _, _ in SIMD2(-Float16(step), 0) }
        let shown = try await (1..<squares.count).async.reduce([Float]()) { _, index in
            let frame = try await scene.send(side) { output in
                .interpolate(
                    FrameInterpolator.Frame(scene.rendered(squares[index], motion: motion, at: Double(index)), after: Double(index - 1), into: output, previousColor: squares[index - 1]),
                    using: interpolator)
            }
            return try await Self.shown(frame)
        }
        let moments = shown.enumerated().reduce(SIMD2<Float>.zero) { sum, pixel in sum + SIMD2(Float(pixel.offset % side), 1) * pixel.element }
        let center = moments.x / moments.y
        let last = Float((squares.count - 1) * step) + Float(edge - 1) / 2
        let previous = last - Float(step)
        #expect(((previous + 1)...(last - 1)).contains(center), "The square stands at \(center) between frames centered at \(previous) and \(last)")
    }

    // --- [SPATIAL_SCALER]

    @Test(.gpu("MetalFX spatial scaling", isMet: { MTLFXSpatialScalerDescriptor.supportsMetal4FX($0) })) func aScalerReadsWhatTheLastPassWroteAndTheNextPassReadsItsOutput() async throws {
        let device = try GPU.current.device
        let flat = SIMD4<UInt8>(51, 153, 204, 255)
        let source = try device.texture(.rgba8, 32, 32) { _, _ in flat }
        let input = try device.output(.rgba8, source.width, source.height, storage: .private)
        let output = try device.output(.rgba8, source.width * 2, source.height * 2, storage: .private)
        let picture = try device.output(.rgba8, output.width, output.height)
        _ = try await Renderer.shared(for: device).run([.copy(from: source, to: input), .upscale(input, to: output), .copy(from: output, to: picture)])
        try picture.raster(.rgba8).expect(matches: Raster(width: output.width, height: output.height) { _, _ in flat }, within: 3)
    }
}
