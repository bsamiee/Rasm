internal import CoreGraphics
public import Fixtures
public import Testing
internal import _Testing_CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Raster<SIMD4<UInt8>> {
    public func expect(matches expected: Self, within tolerance: UInt8 = 0, _ comment: Comment = "Picture", sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        try #require(width == expected.width, comment, sourceLocation: sourceLocation)
        try #require(height == expected.height, comment, sourceLocation: sourceLocation)
        let distances = Raster<UInt8>(width: width, height: height) { x, y in self[x, y].maximumDifference(from: expected[x, y]) }
        let wrong = distances.values.indices.filter { index in distances.values[index] > tolerance }
        try wrong.first.map { first in
            let (y, x) = first.quotientAndRemainder(dividingBy: width)
            Issue.record(
                "\(comment): \(wrong.count) of \(values.count) texels are more than \(tolerance) off, first (\(x), \(y)) with \(self[x, y]) for \(expected[x, y])", sourceLocation: sourceLocation)
            try [("actual", self), ("expected", expected), ("difference", distances.map { distance in SIMD4(distance, distance, distance, .max) })].forEach { name, picture in
                Attachment.record(try picture.image(), named: "\(comment) \(name).png", sourceLocation: sourceLocation)
            }
        }
    }
}
