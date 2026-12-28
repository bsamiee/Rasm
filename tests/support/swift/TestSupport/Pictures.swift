internal import CoreGraphics
public import Fixtures
public import Testing
internal import _Testing_CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Raster<SIMD4<UInt8>> {
    public func expect(matches expected: Self, within tolerance: UInt8 = 0, _ comment: Comment = "Picture", sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        try #require(width == expected.width, comment, sourceLocation: sourceLocation)
        try #require(height == expected.height, comment, sourceLocation: sourceLocation)
        let distances = values.indices.lazy.map { index in values[index].maximumDifference(from: expected.values[index]) }
        let pictures = distances.firstIndex(where: { $0 > tolerance }).map { first in
            let (y, x) = first.quotientAndRemainder(dividingBy: width)
            let difference = Raster<UInt8>(width: width, height: height, values: Array(distances))
            let wrong = difference.values.count { $0 > tolerance }
            Issue.record("\(comment): \(wrong) of \(values.count) texels are more than \(tolerance) off, first (\(x), \(y)) with \(self[x, y]) for \(expected[x, y])", sourceLocation: sourceLocation)
            return [("actual", self), ("expected", expected), ("difference", difference.map { distance in SIMD4(distance, distance, distance, .max) })]
        }
        try pictures?.forEach { name, picture in Attachment.record(try picture.image(), named: "\(comment) \(name).png", sourceLocation: sourceLocation) }
    }
}
