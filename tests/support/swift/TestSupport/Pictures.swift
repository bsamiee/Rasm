internal import CoreGraphics
public import Fixtures
public import Testing
internal import _Testing_CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Raster {
    public func expect(matches expected: Self, within tolerance: UInt8 = 0, _ comment: Comment = "Picture", sourceLocation: SourceLocation = #Testing::sourceLocation) throws
    where Value == SIMD4<UInt8> { try compare(expected, within: tolerance, comment, sourceLocation, preview: { $0 }, matches: { pixel, target in pixel.maximumDifference(from: target) <= tolerance }) }

    public func expect<Channel: SIMDScalar & BinaryFloatingPoint>(
        matches expected: Self, within tolerance: Channel = 0, _ comment: Comment = "Picture", sourceLocation: SourceLocation = #Testing::sourceLocation
    ) throws where Value == SIMD4<Channel> {
        try #require(tolerance.isFinite && tolerance >= 0, comment, sourceLocation: sourceLocation)
        func byte(_ value: Channel) -> UInt8 { value.isFinite ? UInt8((min(1, max(0, value)) * 255).rounded()) : .max }
        try compare(expected, within: tolerance, comment, sourceLocation) { picture in
            picture.map { pixel in SIMD4(byte(pixel.x), byte(pixel.y), byte(pixel.z), byte(pixel.w)) }
        } matches: { pixel, target in
            let delta = pixel - target
            return all((delta .>= -tolerance) .& (delta .<= tolerance))
        }
    }

    private func compare(
        _ expected: Self, within tolerance: some Comparable, _ comment: Comment, _ sourceLocation: SourceLocation, preview: (Self) -> Raster<SIMD4<UInt8>>, matches: (Value, Value) -> Bool
    ) throws {
        func attach(_ name: String, _ picture: Raster<SIMD4<UInt8>>) {
            do { try Attachment.record(picture.image(), named: "\(comment) \(name)", as: .png, sourceLocation: sourceLocation) } catch {
                Issue.record(error, "\(comment) \(name) could not be attached", sourceLocation: sourceLocation)
            }
        }
        func attachPair() {
            attach("actual", preview(self))
            attach("expected", preview(expected))
        }
        do {
            try #require(width == expected.width, comment, sourceLocation: sourceLocation)
            try #require(height == expected.height, comment, sourceLocation: sourceLocation)
        } catch {
            attachPair()
            throw error
        }
        func differs(_ index: Int) -> Bool { !matches(values[index], expected.values[index]) }
        switch values.indices.first(where: differs) {
        case let first?:
            let (y, x) = first.quotientAndRemainder(dividingBy: width)
            let mask: [SIMD4<UInt8>] = values.indices.map { index in index >= first && differs(index) ? SIMD4(repeating: .max) : SIMD4(0, 0, 0, .max) }
            let wrong = mask.count { $0.x != 0 }
            Issue.record("\(comment): \(wrong) of \(values.count) texels are more than \(tolerance) off, first (\(x), \(y)) with \(self[x, y]) for \(expected[x, y])", sourceLocation: sourceLocation)
            attachPair()
            attach("difference", .init(width: width, height: height, values: mask))
        case nil: ()
        }
    }
}
