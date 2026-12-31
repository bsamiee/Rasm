internal import CustomDump
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import MetalPerformanceShaders
internal import Rendering
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func layout(_ shape: [NSNumber]) -> MPSNDArrayDescriptor {
    let descriptor = MPSNDArrayDescriptor(dataType: .float32, shape: shape)
    descriptor.preferPackedRows = true
    return descriptor
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct MetalPerformanceShadersTests {
    private let renderer: Renderer
    private let values = (0..<16).map { index in Float(index) }

    init() throws { renderer = try Renderer.shared(for: GPU.current.device) }

    @Test func frameworkKernelsWorkOverBuffersInACommandOfTheRing() async throws {
        let device = renderer.device
        let (source, twice) = (try device.buffer(values), try device.buffer((0..<16).map { index in Float(index.isMultiple(of: 5) ? 2 : 0) }))
        let results = try (0..<3).map { _ in try device.output(of: Float.self, count: values.count) }
        func array(_ buffer: any MTLBuffer, _ shape: [NSNumber] = [4, 4]) -> MPSNDArray { MPSNDArray(buffer: buffer, offset: 0, descriptor: layout(shape)) }
        let (identity, product) = (MPSNDArrayIdentity(device: device), MPSNDArrayMatrixMultiplication(device: device, sourceCount: 2))
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
            try graph.encode(identity, from: array(source), into: array(results[0]))
            try graph.reshape(identity, from: array(results[0]), into: array(results[1], [2, 8]))
            try graph.encode(product, from: [array(results[1], [4, 4]), array(twice)], into: array(results[2]))
        }.completion()
        expectNoDifference(try results.map { result in try result.values(Float.self, count: values.count) }, [values, values, values.map { value in 2 * value }])
    }

    @Test func anArrayWithoutABufferOrOfAnotherCountIsRefused() async throws {
        let device = renderer.device
        let (source, result) = (try device.buffer(values), try device.output(of: Float.self, count: values.count))
        let identity = MPSNDArrayIdentity(device: device)
        let held = MPSNDArray(buffer: source, offset: 0, descriptor: layout([4, 4]))
        let (short, unheld) = (MPSNDArray(buffer: result, offset: 0, descriptor: layout([2, 4])), MPSNDArray(device: device, descriptor: layout([2, 8])))
        await #expect(throws: RenderingError.unmet(.matchingExtent)) {
            try await renderer.offscreen.submit { graph throws(RenderingError) in try graph.reshape(identity, from: held, into: short) }
        }
        await #expect(throws: RenderingError.unmet(.requiredInput)) {
            try await renderer.offscreen.submit { graph throws(RenderingError) in try graph.reshape(identity, from: held, into: unheld) }
        }
    }
}
