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
        func triangle(movedBy offset: SIMD3<Float>) throws -> (points: any MTLBuffer, descriptor: MTL4PrimitiveAccelerationStructureDescriptor) {
            let points = try device.buffer(([.zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0)] as [SIMD3<Float>]).map { corner in corner + offset })
            let triangle = MTL4AccelerationStructureTriangleGeometryDescriptor()
            triangle.vertexBuffer = MTL4BufferRange(bufferAddress: points.gpuAddress, length: UInt64(points.length))
            (triangle.vertexStride, triangle.vertexFormat, triangle.triangleCount) = (MemoryLayout<SIMD3<Float>>.stride, .float3, 1)
            let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
            (descriptor.geometryDescriptors, descriptor.usage) = ([triangle], .refit)
            return (points, descriptor)
        }
        func distances(to structure: any MTLAccelerationStructure) async throws -> [Float] {
            let distances = try device.output(of: Float.self, count: 2)
            _ = try await renderer.run([
                Pass(
                    "traced", bindings: [.accelerationStructure(0): .accelerationStructure(structure), .buffer(1): .buffer(distances)], library: .pipeline(library),
                    grid: .threads(MTLSize(width: 2, height: 1, depth: 1)))
            ])
            return try distances.values(Float.self, count: 2)
        }
        let (built, moved) = (try triangle(movedBy: .zero), try triangle(movedBy: SIMD3(5, 0, 2)))
        var structure: (any MTLAccelerationStructure)?
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            let first = try graph.build(built.descriptor, reading: [built.points])
            try graph.refit(first, to: moved.descriptor, reading: [moved.points])
            structure = first
        }.completion()
        let refitted = try #require(structure)
        let compact = try await renderer.compacted(refitted)
        let met = try await [distances(to: refitted), distances(to: compact)]
        expectNoDifference(met, [[-1, 3], [-1, 3]])
        #expect((1...refitted.size).contains(compact.size))
    }
}
