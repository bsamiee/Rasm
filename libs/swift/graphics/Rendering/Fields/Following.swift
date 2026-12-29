public import Containers
package import Encoding
internal import MemberwiseInit
internal import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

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

    @unsafe package func record(in arena: RecordArena) -> field_response {
        let entries = knots.lazy.map { knot in field_knot(at: knot.at, value: knot.value) }.sorted { first, second in first.at < second.at }
        let rows = unsafe field_knot_rows(first: arena.list(entries).map { first in unsafe UnsafePointer(first) }, count: UInt32(entries.count), offset: 0)
        return unsafe field_response(knots: rows, blend: blend, measure: measure)
    }
}

public struct Following: Editable, Equatable, Sendable {
    public var field: Field
    public var lane: field_lane
    public var reach: field_reach
    public var response: FieldResponse

    public init(_ field: Field, lane: field_lane = .x, reach: field_reach = .texel, response: FieldResponse = .init()) {
        (self.field, self.lane, self.reach, self.response) = (field, lane, reach, response)
    }

    public init(_ field: Field, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value, lane: field_lane = .x, reach: field_reach = .texel) {
        self.init(field, lane: lane, reach: reach, response: FieldResponse(knots: knots, blend: blend, measure: measure))
    }
}

extension Following {
    package var answered: Field { Field(field_value(value: .one, least: 0, most: 1, unit: parameter_unit_one), .varying(\.value, following: self)) }

    public var inverted: Self { scaled(from: 1, to: 0) }

    public func scaled(from start: Double, to end: Double) -> Self {
        let place = { (share: SIMD4<Float>) in Float(start) + (Float(end) - Float(start)) * share }
        let isPlain = response.knots.isEmpty
        let knots: [FieldResponse.Knot] = isPlain ? [.init(0, 0), .init(1, 1)] : response.knots
        return with { following in
            following.response = FieldResponse(knots: knots.map { knot in .init(knot.at, place(knot.value)) }, blend: isPlain ? .linear : response.blend, measure: response.measure)
        }
    }

    public func combined(_ operation: field_operation = .product, with other: Self) -> Self { Self(answered.combined(operation, with: other.answered)) }

    func held(to limits: ClosedRange<Double>) -> Self {
        let (least, most) = (SIMD4(repeating: Float(limits.lowerBound)), SIMD4(repeating: Float(limits.upperBound)))
        return with { following in following.response.knots = response.knots.map { knot in .init(knot.at, knot.value.clamped(lowerBound: least, upperBound: most)) } }
    }
}

// --- [DESIGNS]

extension FieldResponse {
    package func stated(lanes count: Int) -> [String: JSONValue] {
        let points = knots.map { knot in
            let lanes = (0..<min(count, 4)).map { lane in JSONValue.stated(knot.value[lane]) }
            return JSONValue.array([.stated(knot.at), .stated(Set(lanes).count == 1 ? [lanes[0]] : lanes)])
        }
        return ["knots": points.isEmpty ? nil : .array(points), "blend": blend == .smooth ? nil : blend.stated, "measure": measure == .value ? nil : measure.stated].compactMapValues(\.self)
    }
}

extension FieldResponse.Knot {
    fileprivate init(stated point: JSONValue) throws(RenderingError) {
        let pair: [[Double]] = (point.list ?? []).map { entry in (entry.list ?? [entry]).compactMap(\.stated) }
        let value: [Double] = pair.last?.count == 1 ? Array(repeating: pair[pair.count - 1][0], count: 4) : pair.last ?? []
        switch (pair.count, pair.first?.first, value.count) {
        case (2, let at?, 1...4):
            let lanes: [Float] = (value + Array(repeating: 0, count: 4 - value.count)).map { lane in Float(lane) }
            self.init(Float(at), SIMD4<Float>(lanes))
        case (_, _, _): throw .refused(.init(.malformed, at: "knots", stating: "\(point.text) is no knot, which states a value of the field, then the value of the control there"))
        }
    }
}

extension Following: Codable {
    package func stated(by parts: DesignParts, lanes: Int = 4) throws(RenderingError) -> [String: JSONValue] {
        let answer = ["field": try parts.stated(field), "lane": lane == .x ? nil : lane.stated, "reach": reach == .texel ? nil : reach.stated].compactMapValues(\.self)
        return answer.merging(response.stated(lanes: lanes)) { answer, _ in answer }
    }

    package init(_ stated: JSONValue, by parts: DesignParts) throws(RenderingError) {
        let knots = try (stated["knots"]?.list ?? []).map { point throws(RenderingError) in try FieldResponse.Knot(stated: point) }
        self.init(
            try parts.part(stated["field"] ?? stated), at: knots, blend: try parts.choice("blend", of: stated) ?? .smooth, measure: try parts.choice("measure", of: stated) ?? .value,
            lane: try parts.choice("lane", of: stated) ?? .x, reach: try parts.choice("reach", of: stated) ?? .texel)
    }

    public init(from decoder: any Decoder) throws(any Error) { try self.init(JSONValue(from: decoder), by: DesignParts.of(decoder.userInfo)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try JSONValue.object(stated(by: DesignParts.of(encoder.userInfo))).encode(to: encoder) }
}
