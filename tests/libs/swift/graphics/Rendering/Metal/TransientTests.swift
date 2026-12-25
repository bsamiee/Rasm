@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct TransientTests {
    private static func filled(_ passes: [Pass]) -> [(buffer: ObjectIdentifier, range: Range<Int>)] {
        passes.compactMap { pass in
            switch pass.operation {
            case .fill(let buffer, let range, _): (ObjectIdentifier(buffer), range)
            default: nil
            }
        }
    }

    @Test func passesThatHoldOneTransientShareItsMemoryAndNoOther() throws {
        let device = try GPU.current.device
        let bins = Pass.Transient(bytes: 40)
        let other = Pass.Transient(bytes: 40)
        let program = [Pass.fill(bins, value: 0), Pass.fill(bins, value: 1), Pass.fill(other, value: 2)]
        let pooled = { (transient: Pass.Transient) throws(RenderingError) -> any MTLBuffer in try device.buffer(of: UInt8.self, count: 64, label: transient.label) }
        let first = Self.filled(try Pass.placing(program, in: pooled))
        let second = Self.filled(try Pass.placing(program, in: pooled))
        #expect(first.map(\.range) == [0..<40, 0..<40, 0..<40])
        #expect(first[0].buffer == first[1].buffer)
        #expect(first[1].buffer != first[2].buffer)
        #expect(first[0].buffer != second[0].buffer)
    }
}
