internal import CustomDump
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ComputeSessionResidencyTests {
    private enum SlotA {}
    private enum SlotB {}

    @Test func resizingOneScopeLeavesTheOtherTextureResident() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Scoped")
        let alpha = session.instance("alpha")
        let beta = session.instance("beta")
        let manual = try device.buffer(of: UInt32.self, count: 32, label: "Tests.ManualBuffer")
        try session.track([manual])

        func texture(in scope: ComputeEffectSession, side: Int, graph: borrowing PassGraph) throws(RenderingError) -> any MTLTexture {
            try scope.resources(of: SlotA.self, for: side, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: side, height: side, pixelFormat: .r16Float, label: "Tests.ScopedTexture")
            }
        }

        var betaTexture: (any MTLTexture)?
        let initial = try await ring.submit { graph throws(RenderingError) in
            _ = try texture(in: alpha, side: 16, graph: graph)
            betaTexture = try texture(in: beta, side: 32, graph: graph)
        }
        _ = try await initial.completion()
        expectNoDifference(session.residency.residentAllocationCount, 3)

        let resized = try await ring.submit { graph throws(RenderingError) in
            let replacement = try texture(in: alpha, side: 64, graph: graph)
            expectNoDifference(replacement.width, 64)
        }
        _ = try await resized.completion()
        expectNoDifference(session.residency.trackedAllocationCount, 3)

        alpha.reset()
        expectNoDifference(session.residency.residentAllocationCount, 2)

        let afterAlphaReset = try await ring.submit { graph throws(RenderingError) in
            let cachedBeta = try texture(in: beta, side: 32, graph: graph)
            #expect(cachedBeta === betaTexture)
        }
        _ = try await afterAlphaReset.completion()

        session.reset()
        expectNoDifference(session.residency.residentAllocationCount, 1)

        session.untrack([manual])
        expectNoDifference(session.residency.residentAllocationCount, 0)
    }

    @Test func rejectsEncodingOnASecondFrameRing() async throws {
        let device = try GPU.current.device
        let ringA = try FrameRing(device: device, depth: .double)
        let ringB = try FrameRing(device: device, depth: .double)
        let session = try ComputeEffectSession(ring: ringA, residencyPolicy: .resident, label: "Tests.RingBound")

        func encode(_ graph: inout PassGraph) throws(RenderingError) {
            _ = try session.resources(of: SlotA.self, for: 24, in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: 24, height: 24, pixelFormat: .rgba16Float, label: "Tests.RingTexture")
            }
        }
        let submitted = try await ringA.submit(encode: encode)
        _ = try await submitted.completion()

        await #expect(throws: RenderingError.unmet(.sameRing)) { _ = try await ringB.submit(encode: encode) }
    }

    @Test func aTextureStaysResidentWhileItOrAViewOfItIsTracked() throws {
        let session = ComputeEffectSession(device: try GPU.current.device, residencyPolicy: .resident, label: "Tests.Views")
        let texture = try session.makeTexture(width: 32, height: 32, pixelFormat: .rgba16Float, label: "Tests.Texture")
        let view = try #require(texture.makeTextureView(pixelFormat: texture.pixelFormat))
        try session.track([texture])
        try session.track([view])
        let shared = session.residency.residentAllocationCount
        session.untrack([texture])
        let viewed = session.residency.residentAllocationCount
        session.untrack([view])
        expectNoDifference([shared, viewed, session.residency.residentAllocationCount], [1, 1, 0])
    }

    @Test(arguments: [(.private, 1), (.memoryless, 0)] as [(MTLStorageMode, Int)]) func aTextureWithoutMemoryIsNotMadeResident(storage: MTLStorageMode, resident: Int) throws {
        let device = try GPU.current.device
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 16, mipmapped: false)
        (descriptor.storageMode, descriptor.usage) = (storage, .renderTarget)
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Memoryless")
        try session.track([texture])
        expectNoDifference(session.residency.residentAllocationCount, resident)
    }

    @Test func supportsReentrantAllocatorWithoutDeadlock() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(device: device, residencyPolicy: .resident, label: "Tests.Reentrant")

        let ticket = try await ring.submit { graph throws(RenderingError) in
            _ = try session.instance("outer").resources(of: SlotA.self, for: 16, in: graph) { allocator throws(RenderingError) in
                let inner = try session.instance("inner").resources(of: SlotB.self, for: 8, in: graph) { innerAllocator throws(RenderingError) in
                    try innerAllocator.buffer(of: UInt32.self, count: 8, label: "Tests.InnerBuffer")
                }
                let outer = try allocator.texture(width: 16, height: 16, pixelFormat: .r16Float, label: "Tests.OuterTexture")
                return (outer, inner)
            }
        }
        _ = try await ticket.completion()
        expectNoDifference(session.residency.trackedAllocationCount, 2)
        expectNoDifference(session.residency.residentAllocationCount, 2)
    }
}
