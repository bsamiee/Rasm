internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

extension FrameRing {
    fileprivate func encodingWithoutCommit<Value>(_ encode: (inout PassGraph) throws(RenderingError) -> Value) async throws -> Value {
        var encoded: Value?
        do throws(RenderingError) {
            _ = try await submit { graph throws(RenderingError) in
                encoded = try encode(&graph)
                throw .cancelled
            }
        } catch where error == .cancelled && encoded != nil {}
        return try #require(encoded)
    }
}

extension ComputeEffectSession {
    fileprivate func texture(for owner: Any.Type, side: Int, in graph: borrowing PassGraph) throws(RenderingError) -> any MTLTexture {
        try resources(of: owner, for: .init(side), in: graph) { allocator throws(RenderingError) in try allocator.texture(width: side, height: side, pixelFormat: .r16Float, label: "Tests.Texture") }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ComputeEffectSessionTests {
    private enum First {}
    private enum Second {}

    @Test func aResizedScopeLeavesTheTextureOfAnother() async throws {
        let ring = try FrameRing(device: GPU.current.device, depth: .double)
        let session = ComputeEffectSession(ring: ring)
        session.isResident = true
        let start = ring.residency.persistentUsage.allocations
        func draw(side: Int) async throws -> (resized: any MTLTexture, kept: any MTLTexture) {
            try await ring.encodingWithoutCommit { graph throws(RenderingError) in
                let resized = try session.instance("alpha").texture(for: First.self, side: side, in: graph)
                return (resized: resized, kept: try session.instance("beta").texture(for: First.self, side: 32, in: graph))
            }
        }
        let small = try await draw(side: 16)
        let large = try await draw(side: 64)
        #expect(small.resized.width == 16)
        #expect(large.resized.width == 64)
        #expect(small.kept === large.kept)
        #expect(ring.residency.persistentUsage.allocations == start + 2)
        session.instance("alpha").reset()
        #expect(ring.residency.persistentUsage.allocations == start + 1)
    }

    @Test func aRequestOfAnyScopeIsAnsweredByOneFrame() throws {
        let session = ComputeEffectSession(device: try GPU.current.device)
        session.instance("alpha").requestFrame()
        let answers = (0..<2).map { _ in session.takeFrameRequest() }
        #expect(answers == [true, false])
    }

    @Test func memoryTwoEffectsShareStaysResidentUntilTheLastOneEnds() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let session = ComputeEffectSession(ring: ring)
        session.isResident = true
        let start = ring.residency.persistentUsage.allocations
        let shared = try device.texture(.rgba16Float, 32, 32)
        let view = try #require(shared.makeTextureView(pixelFormat: shared.pixelFormat))
        try await ring.encodingWithoutCommit { graph throws(RenderingError) in
            try session.instance(1).resources(of: First.self, for: .init(0), in: graph) { $0.track(shared) }
            try session.instance(2).resources(of: Second.self, for: .init(0), in: graph) { $0.track(view) }
        }
        #expect(ring.residency.persistentUsage.allocations == start + 1)
        session.instance(1).reset()
        #expect(ring.residency.persistentUsage.allocations == start + 1)
        session.isResident = false
        #expect(ring.residency.persistentUsage.allocations == start)
    }

    @Test func aSessionRefusesTheRingOfAnotherQueue() async throws {
        let device = try GPU.current.device
        let session = ComputeEffectSession(ring: try FrameRing(device: device, depth: .double))
        let other = try FrameRing(device: device, depth: .double)
        await #expect(throws: RenderingError.unmet(.sameRing)) { _ = try await other.submit { graph throws(RenderingError) in _ = try session.texture(for: First.self, side: 24, in: graph) } }
    }

    @Test func anEffectCanAskForTheResourcesOfAnotherWhileItMakesItsOwn() async {
        await #expect(processExitsWith: .success) {
            try await GPU.provide(.metal4) { gpu in
                try await Watchdog(limit: .seconds(60)).run("Nested effect allocation") {
                    let ring = try FrameRing(device: gpu.device, depth: .double)
                    let session = ComputeEffectSession(ring: ring)
                    let sides = try await ring.encodingWithoutCommit { graph throws(RenderingError) in
                        try session.resources(of: First.self, for: .init(16), in: graph) { allocator throws(RenderingError) in
                            let inner = try session.texture(for: Second.self, side: 8, in: graph)
                            return try (inner.width, allocator.texture(width: 16, height: 16, pixelFormat: .r16Float, label: "Tests.Outer").width)
                        }
                    }
                    #expect(sides.0 == 8)
                    #expect(sides.1 == 16)
                }
            }
        }
    }
}
