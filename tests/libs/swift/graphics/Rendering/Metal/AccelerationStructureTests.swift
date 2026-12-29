internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shader = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void traced(raytracing::primitive_acceleration_structure structure [[buffer(0)]], device float* distances [[buffer(1)]], uint index [[thread_position_in_grid]]) {
        const raytracing::ray ray(float3(index == 0 ? 0.25 : 5.25, 0.25, -1), float3(0, 0, 1));
        const auto hit = raytracing::intersector<raytracing::triangle_data>().intersect(ray, structure);
        distances[index] = hit.type == raytracing::intersection_type::none ? -1 : hit.distance;
    }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu("ray tracing", isMet: { $0.supportsRaytracing })) struct AccelerationStructureTests {
    @Test func raysMeetATriangleWhereItsLastRefitMovedIt() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let library = try await PipelineLibrary.compiled(from: shader, on: device)
        let corners: [SIMD3<Float>] = [.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)]
        let (built, moved) = try (device.triangles(corners), device.triangles(corners.map { $0 + SIMD3(5, 0, 2) }))
        (built.descriptor.usage, moved.descriptor.usage) = (.refit, .refit)
        var structure: (any MTLAccelerationStructure)?
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            let first = try graph.build(built.descriptor, reading: [built.points])
            try graph.refit(first, to: moved.descriptor, reading: [moved.points])
            structure = first
        }.completion()
        let refitted = try #require(structure)
        let compact = try await renderer.compacted(refitted)
        func distances(to structure: any MTLAccelerationStructure) async throws -> [Float] {
            let rays = MTLSize(width: 2, height: 1, depth: 1)
            let output = try device.output(of: Float.self, count: rays.width)
            let bindings = Pass.bindings(buffers: [.accelerationStructure(structure), .buffer(output)])
            _ = try await renderer.run([Pass("traced", bindings: bindings, library: .pipeline(library), grid: .threads(rays))])
            return try output.values(Float.self, count: rays.width)
        }
        let met = try await [distances(to: refitted), distances(to: compact)]
        expectNoDifference(met, [[-1, 3], [-1, 3]])
        #expect((1...refitted.size).contains(compact.size))
    }
}
