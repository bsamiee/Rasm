internal import Foundation
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct FieldShareTests {
    @Test func oneFieldMeasuredOverTwoShapesHoldsTheSpreadOfEach() async throws {
        let field = Field.ramp(from: SIMD3(-1, 0, 0), to: SIMD3(1, 0, 0), basis: .side)
        let shapes: [(extent: SIMD2<Float>, count: UInt32, least: Float, most: Float)] = [(SIMD2(2, 1), 524_288, 0, 1), (SIMD2(1, 2), 524_288, 0.25, 0.75), (SIMD2(1, 1), 1_048_576, 0.25, 0.75)]
        let measured = try await SubmissionWaits.retrying { waits throws(RenderingError) -> [Data] in
            try waits.collecting { () throws(RenderingError) -> [Data] in
                try shapes.map { shape throws(RenderingError) -> Data in
                    try RenderingError.require(FieldShare(field: field, measure: .area, extent: shape.extent).measurement(), or: .unmet(.requiredInput)).distribution
                }
            }
        }
        zip(shapes, measured).forEach { shape, distribution in
            let found = unsafe distribution.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: field_distribution.self) }
            let ends = [Float(0), 1].map { share in withUnsafePointer(to: found) { place in unsafe field_distribution_value(place, share) } }
            #expect(found.count == shape.count, "\(shape.extent)")
            #expect(abs(ends[0] - shape.least) < 1 / 256, "\(shape.extent) \(ends)")
            #expect(abs(ends[1] - shape.most) < 1 / 256, "\(shape.extent) \(ends)")
        }
    }
}
