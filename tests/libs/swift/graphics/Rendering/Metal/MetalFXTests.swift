internal import AsyncAlgorithms
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import MetalFX
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Scene: Sendable {
    static let side = 64
    static let limit = Duration.milliseconds(500)

    let ring: FrameRing
    let depth: any MTLTexture
    let still: any MTLTexture
    let upscaler = TemporalUpscaler()

    init(on device: any MTLDevice, depthSide: Int = side) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: depthSide, height: depthSide, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .renderTarget])
        ring = try FrameRing.alone(on: device, limit: Self.limit)
        depth = try #require(device.makeTexture(descriptor: descriptor))
        still = try device.texture(.rg16, Self.side, Self.side) { _, _ in .zero }
    }

    func send(_ width: Int, _ height: Int, _ pass: (any MTLTexture) -> Pass) async throws -> (command: GPUSubmission, picture: any MTLTexture) {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = depth
        (descriptor.depthAttachment.loadAction, descriptor.depthAttachment.storeAction, descriptor.depthAttachment.clearDepth) = (.clear, .store, 1)
        let output = try ring.device.output(.rgba16, width, height, storage: .private)
        let picture = try ring.device.output(.rgba16, width, height)
        let passes = [Pass.render(descriptor: descriptor, label: "Depth"), pass(output), Pass.copy(from: output, to: picture)]
        return (try await ring.submit { graph throws(RenderingError) in try graph.encode(passes) }, picture)
    }

    func board(_ phase: Int, at time: Double, after previous: Double?, side: Int = 128) async throws -> (command: GPUSubmission, picture: any MTLTexture) {
        let color = try ring.device.texture(.rgba16, Self.side, Self.side) { x, y in
            let level = Float16((x + y + phase) % 2)
            return SIMD4(level, level, level, 1)
        }
        return try await send(side, side) { output in .upscale(TemporalUpscaler.Frame(color: color, depth: depth, motion: still, into: output, at: time, previousTime: previous), using: upscaler) }
    }
}

extension MTLTexture { fileprivate var reds: [Float] { get throws { try raster(.rgba16).values.map { Float($0.x) } } } }

private func meanDifference(_ first: [Float], _ second: [Float]) -> Float { zip(first, second).reduce(0) { total, pair in total + abs(pair.0 - pair.1) } / Float(first.count) }

extension Trait where Self == Scoped<GPU> {
    fileprivate static var spatialScaler: Self { .gpu("MetalFX spatial scaling", isMet: { MTLFXSpatialScalerDescriptor.supportsMetal4FX($0) }) }
    fileprivate static var temporalScaler: Self { .gpu("MetalFX temporal scaling", isMet: { MTLFXTemporalScalerDescriptor.supportsMetal4FX($0) }) }
    fileprivate static var denoiser: Self { .gpu("MetalFX denoising", isMet: { MTLFXTemporalDenoisedScalerDescriptor.supportsMetal4FX($0) }) }
    fileprivate static var frameInterpolator: Self { .gpu("MetalFX frame interpolation", isMet: { MTLFXFrameInterpolatorDescriptor.supportsMetal4FX($0) }) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.serialized) struct MetalFXTests {
    enum Restart: CaseIterable {
        case reset
        case anotherSize
        case cut
        case fault
    }

    private static func shown(_ frame: (command: GPUSubmission, picture: any MTLTexture)) async throws -> [Float] {
        _ = try await frame.command.completion()
        return try frame.picture.reds
    }

    // --- [UPSCALER]

    @Test(.temporalScaler) func aFrameOfEqualInputsChangesWithTheFramesBeforeIt() async throws {
        let device = try GPU.current.device
        let scene = try Scene(on: device)
        let first = try await Self.shown(scene.board(0, at: 1, after: nil))
        _ = try await Self.shown(scene.board(1, at: 2, after: 1))
        let third = try await Self.shown(scene.board(0, at: 3, after: 2))
        #expect(meanDifference(first, third) > 0.01, "The scaler starts over at every frame")
    }

    @Test(.temporalScaler, arguments: Restart.allCases) func aFrameWithoutItsHistoryEqualsAFirstFrame(_ restart: Restart) async throws {
        let device = try GPU.current.device
        let scene = try Scene(on: device)
        let side = restart == .anotherSize ? 96 : 128
        let first = try await Self.shown(Scene(on: device).board(1, at: 2, after: nil, side: side))
        _ = try await Self.shown(scene.board(0, at: 1, after: nil))
        switch restart {
        case .reset: scene.upscaler.reset()
        case .fault: try await scene.ring.faulted(after: Scene.limit, behind: #require(device.makeSharedEvent()))
        case .anotherSize, .cut: ()
        }
        let restarted = try await Self.shown(scene.board(1, at: 2, after: restart == .cut ? nil : 1, side: side))
        #expect(meanDifference(first, restarted) < 0.001, "The frame shows what came before it")
    }

    @Test(.temporalScaler) func framesSentAtOnceShowWhatFramesAwaitedInTurnShow() async throws {
        let device = try GPU.current.device
        let (together, inTurn) = (try Scene(on: device), try Scene(on: device))
        let frames = try await Array(
            (0..<3).async.map { index in
                let (time, previous) = (Double(index), index == 0 ? nil : Double(index - 1))
                let sent = try await together.board(index, at: time, after: previous)
                return (sent: sent, expected: try await Self.shown(inTurn.board(index, at: time, after: previous)))
            })
        let differences = try await Array(frames.async.map { frame in meanDifference(try await Self.shown(frame.sent), frame.expected) })
        #expect(differences.filter { $0 >= 0.001 } == [])
    }

    // --- [DENOISER]

    @Test(.denoiser) func aDenoiserHalvesTheNoiseOfAGrayWall() async throws {
        let device = try GPU.current.device
        let scene = try Scene(on: device)
        let denoiser = TemporalDenoiser()
        let side = Scene.side
        let white = try device.texture(.rgba16, side, side) { _, _ in .one }
        let dark = try device.texture(.rgba16, side, side) { _, _ in SIMD4(0.04, 0.04, 0.04, 1) }
        let facing = try device.texture(.rgba16, side, side) { _, _ in SIMD4(0, 0, 1, 0) }
        let rough = try device.texture(.r16, side, side) { _, _ in 1 }
        let projection = simd_float4x4(rows: [SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, -1.001, -0.1), SIMD4(0, 0, -1, 0)])
        var generator = SeededGenerator(seed: 1)
        let errors = try await (0..<8).async.reduce(into: (noisy: Float(0), denoised: Float(1))) { errors, index in
            let noise = (0..<(side * side)).map { _ in Float16.random(in: 0.25...0.75, using: &generator) }
            let color = try device.texture(.rgba16, side, side) { x, y in SIMD4(noise[y * side + x], noise[y * side + x], noise[y * side + x], 1) }
            let frame = try await scene.send(128, 128) { output in
                .denoise(
                    TemporalDenoiser.Frame(
                        color: color, depth: scene.depth, motion: scene.still, diffuseAlbedo: white, specularAlbedo: dark, normal: facing, roughness: rough, into: output, at: Double(index),
                        worldToView: matrix_identity_float4x4, viewToClip: projection, previousTime: index == 0 ? nil : Double(index - 1)), using: denoiser)
            }
            let shown = try await Self.shown(frame)
            errors = (meanDifference(noise.map { Float($0) }, noise.map { _ in 0.5 }), meanDifference(shown, shown.map { _ in 0.5 }))
        }
        #expect(errors.denoised < errors.noisy / 2)
    }

    // --- [INTERPOLATOR]

    @Test(.frameInterpolator, arguments: [nil, MTLRegionMake2D(40, 24, Scene.side, Scene.side)] as [MTLRegion?]) func aFrameBetweenTwoShowsAMovingSquareBetweenItsPlaces(
        motionFills region: MTLRegion?
    ) async throws {
        let device = try GPU.current.device
        let (side, inputSide) = (Scene.side, region == nil ? Scene.side : 2 * Scene.side)
        let scene = try Scene(on: device, depthSide: inputSide)
        let interpolator = FrameInterpolator()
        let squares = try [0, 8, 16, 24, 32].map { left in
            try device.texture(.rgba16, side, side) { x, y in (left..<(left + 16)).contains(x) && (24..<40).contains(y) ? SIMD4<Float16>(1, 1, 1, 1) : SIMD4<Float16>(0, 0, 0, 1) }
        }
        let motion = try device.texture(.rg16, inputSide, inputSide) { x, y in
            let start = region?.origin ?? MTLOrigin(x: 0, y: 0, z: 0)
            return (start.x..<(start.x + side)).contains(x) && (start.y..<(start.y + side)).contains(y) ? SIMD2(-8, 0) : SIMD2(8, 0)
        }
        let projection = simd_float4x4(rows: [SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, -1.001, -0.1), SIMD4(0, 0, -1, 0)])
        let shown = try await (1..<squares.count).async.reduce([Float]()) { _, index in
            let frame = try await scene.send(side, side) { output in
                .interpolate(
                    FrameInterpolator.Frame(
                        color: squares[index], depth: scene.depth, motion: motion, into: output, between: Double(index - 1), and: Double(index), fieldOfView: 90, depthRange: 0.1...100,
                        worldToView: matrix_identity_float4x4, viewToClip: projection, previousColor: squares[index - 1], inputRegion: region), using: interpolator)
            }
            return try await Self.shown(frame)
        }
        let light: Float = shown.reduce(0) { total, red in total + red }
        let center: Float = shown.enumerated().reduce(0) { total, pixel in total + Float(pixel.offset % side) * pixel.element } / light
        #expect((32.5...38.5).contains(center), "The square stands at \(center) four frames after the reset, and at 31.5 and 39.5 in the two frames around it")
    }

    // --- [SPATIAL_SCALER]

    @Test(.spatialScaler) func aScalerReadsWhatTheLastPassWroteAndTheNextPassReadsItsOutput() async throws {
        let device = try GPU.current.device
        let flat = SIMD4<UInt8>(51, 153, 204, 255)
        let source = try device.texture(.rgba8, 32, 32) { _, _ in flat }
        let (input, output) = (try device.output(.rgba8, 32, 32, storage: .private), try device.output(.rgba8, 64, 64, storage: .private))
        let picture = try device.output(.rgba8, 64, 64)
        _ = try await Renderer.shared(for: device).run([.copy(from: source, to: input), .upscale(input, to: output), .copy(from: output, to: picture)])
        try picture.raster(.rgba8).expect(matches: Raster(width: 64, height: 64) { _, _ in flat }, within: 3)
    }
}
