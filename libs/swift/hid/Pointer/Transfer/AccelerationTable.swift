internal import Algorithms
internal import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct AccelerationTable: Codable, Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let index: Double
        public let points: [SIMD2<Double>]

        func ordinate(at x: Double, endingAt cursor: Int? = nil, normalized: Bool = false) -> Double {
            let end = min(cursor ?? points.partitioningIndex { $0.x >= x }, points.count - 1)
            let knot = points[end]
            let start = end == 0 ? SIMD2<Double>.zero : points[end - 1]
            let delta = knot - start
            let slope = delta.y / delta.x
            return switch x {
            case knot.x: normalized ? knot.y / x : knot.y
            case _ where normalized && end == 0: slope
            case _ where normalized: (start.y / x).addingProduct((x - start.x) / x, slope)
            default: start.y.addingProduct(x - start.x, slope)
            }
        }
    }

    public enum Signature: UInt32, Sendable {
        case standard = 0x4032_3030
        case multitouch = 0x5553_422A
    }

    private static let rowHeader = MemoryLayout<Int32>.size + MemoryLayout<UInt16>.size
    private static let knotSize = MemoryLayout<SIMD2<Int32>>.size

    public static let hostDefault = Self(
        signature: .standard, scale: 0.5,
        rows: [
            Row(index: 0, points: [SIMD2(1, 1)]),
            Row(
                index: 1,
                points: [
                    SIMD2(0x0.713Bp0, 0.375), SIMD2(0x4.4EC5p0, 16.5), SIMD2(12, 95), SIMD2(0x16.EC4Fp0, 139), SIMD2(0x1D.3B14p0, 148.5), SIMD2(0x22.7627p0, 150), SIMD2(0x24.6276p0, 150),
                    SIMD2(38, 150), SIMD2(40, 150)
                ])
        ])

    public let signature: Signature
    public let scale: Double
    public let rows: [Row]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccelerationTable {
    public init(scale: Double, rows: [(index: Double, points: [SIMD2<Double>])], signature: Signature = .standard) throws(PointerError) {
        func count(_ size: Int) throws(PointerError) { try PointerError.require(UInt16(exactly: size) != nil, .unrepresentable(Double(size))) }
        func fixed(_ value: Double) throws(PointerError) { try PointerError.require(value.fixedPointWord != nil, .unrepresentable(value)) }
        try count(rows.count)
        try fixed(scale)
        let values = try rows.map { index, points throws(PointerError) in
            try count(points.count)
            try fixed(index)
            try points.forEach { point throws(PointerError) in
                try fixed(point.x)
                try fixed(point.y)
            }
            return Row(index: index, points: points)
        }
        let bytes = Self(signature: signature, scale: scale, rows: values).data
        try self.init(parsing: bytes.bytes)
    }

    public init(parsing bytes: borrowing RawSpan) throws(PointerError) {
        var offset = 0
        scale = try bytes.fixed(at: &offset)
        let start = offset
        signature = try PointerError.require(Signature(rawValue: bytes.word(at: &offset)), or: .malformedTable(offset: start, .signature))
        rows = try bytes.records(at: &offset, width: Self.rowHeader + Self.knotSize) { offset, previous throws(PointerError) -> Row in
            let index = try bytes.fixed(at: &offset, after: previous?.index)
            let points = try bytes.records(at: &offset, width: Self.knotSize) { offset, previous throws(PointerError) -> SIMD2<Double> in
                try SIMD2(bytes.fixed(at: &offset, after: previous?.x ?? 0), bytes.fixed(at: &offset))
            }
            return Row(index: index, points: points)
        }
        try PointerError.require(offset == bytes.byteCount, .malformedTable(offset: offset, .trailing))
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let bytes = try decoder.singleValueContainer().decode(Data.self)
        try self.init(parsing: bytes.bytes)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var field = encoder.singleValueContainer()
        try field.encode(data)
    }

    public var data: Data {
        let header = Self.rowHeader + MemoryLayout<Signature.RawValue>.size
        let size = rows.reduce(header) { size, row in size + Self.rowHeader + row.points.count * Self.knotSize }
        var bytes = Data(count: size)
        var offset = 0
        func append<Word: FixedWidthInteger & FullyInhabited>(_ word: Word) {
            var destination = bytes.mutableBytes
            destination.storeBytes(of: word, toByteOffset: offset, as: Word.self, .bigEndian)
            offset += MemoryLayout<Word>.size
        }
        func fixed(_ value: Double) { append(Int32((value * Double.fixedPointScale).rounded())) }
        fixed(scale)
        append(signature.rawValue)
        append(UInt16(rows.count))
        rows.forEach { row in
            fixed(row.index)
            append(UInt16(row.points.count))
            row.points.forEach { point in
                fixed(point.x)
                fixed(point.y)
            }
        }
        return bytes
    }

    func points(at index: Double) throws(PointerError) -> [SIMD2<Double>] {
        try Range.nonnegative.check(index)
        let position = rows.partitioningIndex { row in row.index >= index }
        let upper = rows[min(position, rows.count - 1)]
        let lower = upper.index > index ? rows[max(position - 1, 0)] : upper
        switch upper.index {
        case index: return upper.points
        case lower.index:
            try PointerError.require(upper.index > -1, .unsupportedDomain)
            return try upper.points.map { point throws(PointerError) in SIMD2(point.x, try point.y.scaled(by: index + 1, dividedBy: upper.index + 1).finite) }
        default:
            let fraction = (index - lower.index) / (upper.index - lower.index)
            let knots = sequence(state: (low: lower.points[...], high: upper.points[...])) { remaining -> SIMD2<Double>? in
                let next: Double? =
                    switch (remaining.low.first?.x, remaining.high.first?.x) {
                    case (let left?, let right?): min(left, right)
                    case (let left, let right): left ?? right
                    }
                return next.map { x in
                    func ordinate(_ row: Row, _ points: inout ArraySlice<SIMD2<Double>>) -> Double { points.first?.x == x ? points.removeFirst().y : row.ordinate(at: x, endingAt: points.startIndex) }
                    let start = ordinate(lower, &remaining.low)
                    let end = ordinate(upper, &remaining.high)
                    return SIMD2(x, min(start, end).addingProduct(abs(end - start), fraction))
                }
            }
            return Array(capacity: lower.points.count + upper.points.count) { points in knots.forEach { points.append($0) } }
        }
    }
}

extension RawSpan {
    fileprivate func word<Word: FixedWidthInteger & ConvertibleFromBytes>(at offset: inout Int, as type: Word.Type = Word.self) throws(PointerError) -> Word {
        let word = try PointerError.require(loadUnaligned(fromByteOffset: offset, as: type, .bigEndian), or: .malformedTable(offset: offset, .truncated))
        offset += MemoryLayout<Word>.size
        return word
    }

    fileprivate func fixed(at offset: inout Int, after previous: Double? = nil) throws(PointerError) -> Double {
        let start = offset
        let value = Double(try word(at: &offset, as: Int32.self)) / Double.fixedPointScale
        try PointerError.require(previous.map { value > $0 } ?? true, .malformedTable(offset: start, .order))
        return value
    }

    fileprivate func records<Record>(at offset: inout Int, width: Int, read: (inout Int, Record?) throws(PointerError) -> Record) throws(PointerError) -> [Record] {
        let start = offset
        let count = Int(try word(at: &offset, as: UInt16.self))
        try PointerError.require(count > 0, .malformedTable(offset: start, .empty))
        return try Array(capacity: Swift.min(count, (byteCount - offset) / width)) { records throws(PointerError) in
            try (0..<count).forEach { index throws(PointerError) in
                let next = try read(&offset, index == 0 ? nil : records[index - 1])
                records.append(next)
            }
        }
    }
}
