internal import AsyncAlgorithms
internal import Concurrency
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    static uint spun(uint seed) {
        for (uint round = 0; round < 16384; round++) { seed = seed * 2654435761u + 12345u; }
        return seed;
    }

    kernel void late(texture2d<uint, access::read> source [[texture(0)]], texture2d<uint, access::write> target [[texture(1)]], uint2 at [[thread_position_in_grid]]) {
        uint delay = spun(at.x * 65537 + at.y);
        target.write(uint4(source.read(at).x + delay), at);
    }

    kernel void early(texture2d<uint, access::read> source [[texture(0)]], texture2d<uint, access::write> target [[texture(1)]], uint2 at [[thread_position_in_grid]]) {
        target.write(source.read(at) + 1, at);
    }

    vertex float4 covering(uint corner [[vertex_id]]) { return float4(corner == 1 ? 3 : -1, corner == 2 ? 3 : -1, 0, 1); }

    fragment uint4 drawn(float4 at [[position]], texture2d<uint, access::read> source [[texture(0)]]) { return source.read(uint2(at.xy)) + 1; }
    """

private struct Step {
    let gain: UInt32
    let offset: UInt32

    var twice: Self { Self(gain: gain &* gain, offset: gain &* offset &+ offset) }
}

enum PassProgram {
    case readsWhatWasWritten
    case overwritesWhatIsRead
    case copiesWhatWasWritten
    case drawsWhatWasWritten
    case sharesOnePlaceOfAHeap

    private static let side = 256
    private static let spun = (0..<14).reduce(Step(gain: 2_654_435_761, offset: 12_345)) { step, _ in step.twice }

    private static func picture(_ seed: UInt32) -> Raster<UInt32> { Raster(width: side, height: side) { x, y in UInt32(y * side + x) &* seed } }

    private static func texels(_ texel: (_ first: UInt32, _ second: UInt32, _ delay: UInt32) -> UInt32) -> Raster<UInt32> {
        let (first, second) = (picture(3), picture(5))
        return Raster(width: side, height: side) { x, y in texel(first[x, y], second[x, y], UInt32(x * 65_537 + y) &* spun.gain &+ spun.offset) }
    }

    var expected: [Raster<UInt32>] {
        switch self {
        case .readsWhatWasWritten, .drawsWhatWasWritten: [Self.texels { first, _, delay in first &+ delay &+ 1 }, Self.texels { first, _, delay in first &+ 2 &* delay &+ 2 }]
        case .overwritesWhatIsRead:
            [Self.texels { first, _, delay in first &+ delay }, Self.texels { _, second, delay in second &+ 1 &+ delay }, Self.texels { first, _, delay in first &+ delay &+ 1 }]
        case .copiesWhatWasWritten: [Self.texels { first, _, delay in first &+ delay }, Self.texels { first, _, delay in first &+ 2 &* delay }]
        case .sharesOnePlaceOfAHeap: [Self.texels { first, _, delay in first &+ 1 &+ delay }, Self.texels { _, second, delay in second &+ 1 &+ delay }]
        }
    }

    func prepared(on device: any MTLDevice, using library: PipelineLibrary) throws -> (passes: [Pass], pictures: [any MTLTexture]) {
        func source(_ seed: UInt32) throws -> any MTLTexture {
            let picture = Self.picture(seed)
            return try device.texture(.r32UInt, Self.side, Self.side) { x, y in picture[x, y] }
        }
        func target() throws -> any MTLTexture { try device.output(.r32UInt, Self.side, Self.side) }
        func pass(_ kernel: String, _ source: any MTLTexture, _ target: any MTLTexture) -> Pass {
            Pass(kernel, bindings: [.texture(0): .texture(source), .texture(1): .texture(target)], library: .pipeline(library))
        }
        func draw(_ source: any MTLTexture, _ target: any MTLTexture) -> Pass {
            .render(into: target) {
                Pass.RenderCommand.draw(
                    .functions(vertex: "covering", fragment: "drawn", library: .pipeline(library)), .primitives(.triangle, vertexCount: 3), fragmentBindings: [.texture(0): .texture(source)])
            }
        }
        let (first, second) = (try source(3), try source(5))
        let (a, b, c, d) = (try target(), try target(), try target(), try target())
        switch self {
        case .readsWhatWasWritten: return ([pass("late", first, a), pass("early", a, b), pass("late", b, c), pass("early", c, d)], [b, d])
        case .overwritesWhatIsRead: return ([pass("late", first, a), pass("early", second, first), pass("late", first, b), pass("early", a, first)], [a, b, first])
        case .copiesWhatWasWritten: return ([pass("late", first, a), .copy(from: a, to: b), pass("late", b, c), .copy(from: c, to: d)], [b, d])
        case .drawsWhatWasWritten: return ([pass("late", first, a), draw(a, b), pass("late", b, c), draw(c, d)], [b, d])
        case .sharesOnePlaceOfAHeap:
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Uint, width: Self.side, height: Self.side, mipmapped: false)
            (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .shaderWrite])
            let layout = MTLHeapDescriptor()
            (layout.type, layout.storageMode, layout.size) = (.placement, .private, device.heapTextureSizeAndAlign(descriptor: descriptor).size)
            let heap = try #require(device.makeHeap(descriptor: layout))
            let (one, other) = (try #require(heap.makeTexture(descriptor: descriptor, offset: 0)), try #require(heap.makeTexture(descriptor: descriptor, offset: 0)))
            return ([pass("early", first, one), pass("late", one, a), pass("early", second, other), pass("late", other, b)], [a, b])
        }
    }
}

private func expectPictures(of program: PassProgram, passesPerCommand: Int, on device: any MTLDevice) async throws {
    let library = try await PipelineLibrary.compiled(from: shaders, on: device)
    let ring = try FrameRing(device: device)
    let expected = program.expected
    try await (0..<5).async.forEach { _ in
        let (passes, pictures) = try program.prepared(on: device, using: library)
        let commands = try await Array(passes.async.chunks(ofCount: passesPerCommand).map { passes in try await ring.submit { graph throws(RenderingError) in try graph.encode(passes) } })
        try await commands.async.forEach { command in _ = try await command.completion() }
        let wrongTexels = try zip(pictures, expected).map { picture, wanted in try zip(picture.raster(.r32UInt).values, wanted.values).count { drawn, texel in drawn != texel } }
        #expect(wrongTexels == expected.map { _ in 0 })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct PassOrderTests {
    @Test(arguments: [.readsWhatWasWritten, .overwritesWhatIsRead, .copiesWhatWasWritten, .drawsWhatWasWritten] as [PassProgram], [1, 2, 4])
    func passesSeeWhatThePassesBeforeThemWroteHoweverManyShareACommand(_ program: PassProgram, _ passesPerCommand: Int) async throws {
        try await expectPictures(of: program, passesPerCommand: passesPerCommand, on: GPU.current.device)
    }

    @Test(arguments: [1, 2, 4]) func texturesAtOnePlaceOfAHeapKeepTheirPicturesApartHoweverManyPassesShareACommand(_ passesPerCommand: Int) async {
        await #expect(processExitsWith: .success) { [passesPerCommand] in
            try await GPU.withoutShaderValidation { gpu in try await expectPictures(of: .sharesOnePlaceOfAHeap, passesPerCommand: passesPerCommand, on: gpu.device) }
        }
    }
}
