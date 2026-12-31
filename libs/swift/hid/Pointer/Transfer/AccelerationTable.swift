internal import Algorithms
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct AccelerationTable: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let index: Double
        public let points: [SIMD2<Double>]
    }

    private static let signatures = ["@200", "USB*"].map { text in text.utf8.reduce(UInt32.zero) { word, byte in word << 8 | UInt32(byte) } }

    public let scale: Double
    public let rows: [Row]

    public init(parsing bytes: borrowing RawSpan) throws(PointerError) {
        var offset = 0
        var previous: Int32?
        scale = Double(try bytes.word(at: &offset, as: Int32.self)) / Double.fixedPointScale
        _ = try bytes.word(at: &offset, as: UInt32.self, or: .signature, where: Self.signatures.contains)
        rows = try (0..<bytes.word(at: &offset, as: UInt16.self, or: .empty) { count in count > 0 }).map { _ throws(PointerError) in
            let selector = try bytes.word(at: &offset, as: Int32.self, or: .order) { index in previous.map { index > $0 } ?? true }
            previous = selector
            var x = Int32.zero
            let points: [SIMD2<Double>] = try (0..<bytes.word(at: &offset, as: UInt16.self, or: .empty) { count in count > 0 }).map { _ throws(PointerError) in
                x = try bytes.word(at: &offset, or: .order) { knot in knot > x }
                return SIMD2(Double(x), Double(try bytes.word(at: &offset, as: Int32.self))) / Double.fixedPointScale
            }
            return Row(index: Double(selector) / Double.fixedPointScale, points: points)
        }
        try PointerError.require(offset == bytes.byteCount, .malformedTable(offset: offset, .trailing))
    }

    func points(at index: Double) throws(PointerError) -> [SIMD2<Double>] {
        try Range.nonnegative.check(index)
        let position = rows.partitioningIndex { row in row.index >= index }
        let upper = rows[min(position, rows.count - 1)]
        let lower = upper.index > index ? rows[max(position - 1, 0)] : upper
        switch upper.index {
        case lower.index:
            try PointerError.require(upper.index > -1, .unsupportedDomain)
            let multiplier = (index + 1) / (upper.index + 1)
            return try upper.points.map { point throws(PointerError) in SIMD2(point.x, try (point.y * multiplier).finite) }
        default:
            let fraction = (index - lower.index) / (upper.index - lower.index)
            func ordinate(_ x: Double, on points: [SIMD2<Double>], at index: Int) -> Double {
                let end = min(index, points.count - 1)
                let previous = end == 0 ? SIMD2<Double>.zero : points[end - 1]
                let delta = points[end] - previous
                return previous.y + (x - previous.x) * (delta.y / delta.x)
            }
            let knots = sequence(state: (low: 0, high: 0)) { cursor -> SIMD2<Double>? in
                let left = cursor.low < lower.points.count ? lower.points[cursor.low].x : Double.infinity
                let right = cursor.high < upper.points.count ? upper.points[cursor.high].x : Double.infinity
                let x = min(left, right)
                let start = ordinate(x, on: lower.points, at: cursor.low)
                let end = ordinate(x, on: upper.points, at: cursor.high)
                cursor.low += left == x ? 1 : 0
                cursor.high += right == x ? 1 : 0
                return x.isFinite ? SIMD2(x, min(start, end) + abs(end - start) * fraction) : nil
            }
            return Array(knots)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RawSpan {
    fileprivate func word<Word: FixedWidthInteger & ConvertibleFromBytes>(
        at offset: inout Int, as _: Word.Type = Word.self, or fault: PointerError.TableFault = .truncated, where isValid: (Word) -> Bool = { _ in true }
    ) throws(PointerError) -> Word {
        let word = try Word(bigEndian: PointerError.require(loadUnaligned(fromByteOffset: offset, as: Word.self), or: .malformedTable(offset: offset, .truncated)))
        try PointerError.require(isValid(word), .malformedTable(offset: offset, fault))
        offset += MemoryLayout<Word>.size
        return word
    }
}
