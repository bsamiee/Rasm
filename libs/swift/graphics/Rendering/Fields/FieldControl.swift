internal import MemberwiseInit
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldNumber {
    static var lanes: Int { get }
    static var scalar: parameter_scalar { get }
}

@MemberwiseInit(.public) public struct FieldResponse: Equatable, Sendable {
    public struct Knot: Hashable, Sendable {
        public var at: Float
        public var value: SIMD4<Float>

        public init(_ at: Float, _ value: SIMD4<Float>) { (self.at, self.value) = (at, value) }

        public init(_ at: Float, _ value: Float) { self.init(at, SIMD4(repeating: value)) }
    }

    public var knots: [Knot] = []
    public var blend: field_blend = .smooth
    public var measure: field_measure = .value
}

public struct Following: Equatable, Sendable {
    public var field: Field
    public var lane: field_lane
    public var reach: field_reach
    public var response: FieldResponse

    public init(_ field: Field, lane: field_lane = .x, reach: field_reach = .texel, response: FieldResponse = .init()) {
        (self.field, self.lane, self.reach, self.response) = (field, lane, reach, response)
    }

    package var answered: Field { Field(field_value(value: .one, least: 0, most: 1, unit: parameter_unit_one), .varying(\.value, following: self)) }

    public func scaled(from start: Double, to end: Double) -> Self {
        let place = { (share: SIMD4<Float>) in Float(start) + (Float(end) - Float(start)) * share }
        let knots: [FieldResponse.Knot] = response.knots.isEmpty ? [.init(0, 0), .init(1, 1)] : response.knots
        var copy = self
        copy.response = FieldResponse(knots: knots.map { knot in .init(knot.at, place(knot.value)) }, blend: response.knots.isEmpty ? .linear : response.blend, measure: response.measure)
        return copy
    }

    public var inverted: Self { scaled(from: 1, to: 0) }

    fileprivate func held(to limits: ClosedRange<Double>) -> Self {
        let (least, most) = (SIMD4(repeating: Float(limits.lowerBound)), SIMD4(repeating: Float(limits.upperBound)))
        var copy = self
        copy.response.knots = response.knots.map { knot in .init(knot.at, knot.value.clamped(lowerBound: least, upperBound: most)) }
        return copy
    }

    public func combined(_ operation: field_operation = .product, with other: Self) -> Self { Self(answered.combined(operation, with: other.answered)) }

    public init(_ field: Field, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value, lane: field_lane = .x, reach: field_reach = .texel) {
        self.init(field, lane: lane, reach: reach, response: FieldResponse(knots: knots, blend: blend, measure: measure))
    }
}

public struct FieldControl: Equatable, Sendable {
    package struct Row: Equatable, Sendable {
        package let list: Int
        package let index: Int
    }

    package private(set) var offset: Int
    package let lanes: Int
    package let scalar: parameter_scalar
    package private(set) var row: Row?
    public let following: Following

    public init<Record: BitwiseCopyable, Number: FieldNumber>(_ member: KeyPath<Record, Number>, following: Following) {
        (offset, lanes, scalar, row) = (MemoryLayout<Record>.place(of: member), Number.lanes, Number.scalar, nil)
        self.following = following.held(to: RecordLayout(of: Record.self).limits(at: offset))
    }

    public init<Record: BitwiseCopyable, Rows: FieldRows, Number: FieldNumber>(_ member: KeyPath<Rows.Row, Number>, ofRow index: Int, in rows: KeyPath<Record, Rows>, following: Following) {
        (offset, lanes, scalar) = (MemoryLayout<Rows.Row>.place(of: member), Number.lanes, Number.scalar)
        row = Row(list: MemoryLayout<Record>.place(of: rows), index: index)
        self.following = following.held(to: RecordLayout(of: Rows.Row.self).limits(at: offset))
    }

    internal func moved(by start: Int) -> Self {
        var copy = self
        (copy.offset, copy.row) = (row == nil ? offset + start : offset, row.map { row in Row(list: row.list + start, index: row.index) })
        return copy
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldNumber { public static var lanes: Int { 1 } }

extension Float: FieldNumber { public static var scalar: parameter_scalar { parameter_scalar_float32 } }

extension UInt32: FieldNumber { public static var scalar: parameter_scalar { parameter_scalar_uint32 } }

extension Int32: FieldNumber { public static var scalar: parameter_scalar { parameter_scalar_int32 } }

extension UInt16: FieldNumber { public static var scalar: parameter_scalar { parameter_scalar_uint16 } }

extension UInt8: FieldNumber { public static var scalar: parameter_scalar { parameter_scalar_uint8 } }

extension SIMD2: FieldNumber where Scalar: FieldNumber {
    public static var lanes: Int { scalarCount }
    public static var scalar: parameter_scalar { Scalar.scalar }
}

extension SIMD3: FieldNumber where Scalar: FieldNumber {
    public static var lanes: Int { scalarCount }
    public static var scalar: parameter_scalar { Scalar.scalar }
}

extension SIMD4: FieldNumber where Scalar: FieldNumber {
    public static var lanes: Int { scalarCount }
    public static var scalar: parameter_scalar { Scalar.scalar }
}

extension packed_float3: FieldNumber {
    public static var lanes: Int { 3 }
    public static var scalar: parameter_scalar { parameter_scalar_float32 }
}
