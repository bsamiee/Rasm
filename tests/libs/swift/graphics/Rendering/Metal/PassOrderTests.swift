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

enum PassProgram {
    case readsWhatWasWritten
    case overwritesWhatIsRead
    case copiesWhatWasWritten
    case drawsWhatWasWritten
    case sharesOnePlaceOfAHeap

    private static let side = 256

    private static let spun: (gain: UInt32, offset: UInt32) = (0..<16_384.trailingZeroBitCount).reduce((gain: 2_654_435_761, offset: 12_345)) { step, _ in
        let offset = step.gain &* step.offset &+ step.offset
        return (step.gain &* step.gain, offset)
    }

    var expected: [Raster<UInt32>] {
        let outputs: [(seed: UInt32, delays: UInt32, increments: UInt32)] =
            switch self {
            case .readsWhatWasWritten, .drawsWhatWasWritten: [(3, 1, 1), (3, 2, 2)]
            case .overwritesWhatIsRead: [(3, 1, 0), (5, 1, 1), (3, 1, 1)]
            case .copiesWhatWasWritten: [(3, 1, 0), (3, 2, 0)]
            case .sharesOnePlaceOfAHeap: [(3, 1, 1), (5, 1, 1)]
            }
        return outputs.map { seed, delays, increments in
            Raster(width: Self.side, height: Self.side) { x, y in
                let delay = UInt32(x * 65_537 + y) &* Self.spun.gain &+ Self.spun.offset
                return UInt32(y * Self.side + x) &* seed &+ delays &* delay &+ increments
            }
        }
    }

    func prepared(using library: PipelineLibrary) throws -> (passes: [Pass], pictures: [any MTLTexture]) {
        let device = library.device
        func source(_ seed: UInt32) throws -> any MTLTexture { try device.texture(.r32UInt, Self.side, Self.side) { x, y in UInt32(y * Self.side + x) &* seed } }
        func target() throws -> any MTLTexture { try device.output(.r32UInt, Self.side, Self.side) }
        func pass(_ kernel: String, _ source: any MTLTexture, _ target: any MTLTexture) -> Pass { Pass(kernel, bindings: Pass.bindings([source, target]), library: .pipeline(library)) }
        let (first, a, b) = (try source(3), try target(), try target())
        func chain(_ next: (any MTLTexture, any MTLTexture) -> Pass) throws -> (passes: [Pass], pictures: [any MTLTexture]) {
            let (c, d) = (try target(), try target())
            return ([pass("late", first, a), next(a, b), pass("late", b, c), next(c, d)], [b, d])
        }
        func overlapping() throws -> (passes: [Pass], pictures: [any MTLTexture]) {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Uint, width: Self.side, height: Self.side, mipmapped: false)
            (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .shaderWrite])
            let layout = MTLHeapDescriptor()
            (layout.type, layout.storageMode, layout.size) = (.placement, .private, device.heapTextureSizeAndAlign(descriptor: descriptor).size)
            let heap = try #require(device.makeHeap(descriptor: layout))
            let (one, other) = (try #require(heap.makeTexture(descriptor: descriptor, offset: 0)), try #require(heap.makeTexture(descriptor: descriptor, offset: 0)))
            return ([pass("early", first, one), pass("late", one, a), pass("early", try source(5), other), pass("late", other, b)], [a, b])
        }
        return switch self {
        case .sharesOnePlaceOfAHeap: try overlapping()
        case .readsWhatWasWritten: try chain { source, target in pass("early", source, target) }
        case .overwritesWhatIsRead: ([pass("late", first, a), pass("early", try source(5), first), pass("late", first, b), pass("early", a, first)], [a, b, first])
        case .copiesWhatWasWritten: try chain { source, target in .copy(from: source, to: target) }
        case .drawsWhatWasWritten:
            try chain { source, target in
                .render(into: target) {
                    Pass.RenderCommand.draw(
                        .functions(vertex: "covering", fragment: "drawn", library: .pipeline(library)), .primitives(.triangle, vertexCount: 3), fragmentBindings: [.texture(0): .texture(source)])
                }
            }
        }
    }
}

private func expectPictures(of program: PassProgram, passesPerCommand: Int, on device: any MTLDevice) async throws {
    let library = try await PipelineLibrary.compiled(from: shaders, on: device)
    let ring = try FrameRing(device: device)
    let expected = program.expected
    try await (0..<5).async.forEach { _ in
        let (passes, pictures) = try program.prepared(using: library)
        let commands = try await Array(passes.async.chunks(ofCount: passesPerCommand).map { passes in try await ring.submit { graph throws(RenderingError) in try graph.encode(passes) } })
        try await commands.async.forEach { command in _ = try await command.completion() }
        try #require(pictures.count == expected.count)
        let wrongTexels = try zip(pictures, expected).map { picture, wanted in
            let drawn = try picture.raster(.r32UInt)
            #expect([drawn.width, drawn.height] == [wanted.width, wanted.height])
            return zip(drawn.values, wanted.values).count { actual, expected in actual != expected }
        }
        #expect(wrongTexels == expected.map { _ in 0 })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct PassOrderTests {
    @Test func aCombinedAttachmentSharesItsStorageButTransfersOnlyOneAspectAtATime() throws {
        let device = try GPU.current.device
        let combined = try device.texture(.depth32Float_stencil8, 4, 2, usage: .renderTarget, storage: .private)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = combined
        descriptor.stencilAttachment.texture = combined
        descriptor.depthAttachment.storeAction = .store
        descriptor.stencilAttachment.storeAction = .store
        let attachments = try RenderAttachments(descriptor, device: device)
        #expect(attachments.usages.count == 2)
        #expect(throws: RenderingError.unmet(.pixelFormat(.depth32Float_stencil8))) { try RenderAttachments(.color(combined, load: .clear), device: device) }
        let region = MTLRegionMake2D(0, 0, 4, 2)
        #expect(throws: RenderingError.unmet(.parameters)) { try combined.transfer(into: region, slice: 0, level: 0, options: [], bytesPerRow: 32) }
        let depth = try combined.transfer(into: region, slice: 0, level: 0, options: .depthFromDepthStencil, bytesPerRow: 16)
        let stencil = try combined.transfer(into: region, slice: 0, level: 0, options: .stencilFromDepthStencil, bytesPerRow: 4)
        #expect(depth.required_bytes == 32)
        #expect(stencil.required_bytes == 8)
    }

    @Test(arguments: [.readsWhatWasWritten, .overwritesWhatIsRead, .copiesWhatWasWritten, .drawsWhatWasWritten] as [PassProgram], [1, 2, 4])
    func passesSeeWhatThePassesBeforeThemWroteHoweverManyShareACommand(_ program: PassProgram, _ passesPerCommand: Int) async throws {
        try await expectPictures(of: program, passesPerCommand: passesPerCommand, on: GPU.current.device)
    }

    @Test(arguments: [1, 2, 4]) func texturesAtOnePlaceOfAHeapKeepTheirPicturesApartHoweverManyPassesShareACommand(_ passesPerCommand: Int) async {
        await #expect(processExitsWith: .success) { [passesPerCommand] in
            try await ExitTest.current?.withoutShaderValidation { gpu in try await expectPictures(of: .sharesOnePlaceOfAHeap, passesPerCommand: passesPerCommand, on: gpu.device) }
        }
    }
}
