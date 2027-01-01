public import Containers
package import Encoding
internal import MemberwiseInit
internal import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FieldResponse: Hashable, Sendable {
    public struct Knot: Hashable, Sendable {
        public var at: Float { didSet { original = oldValue == at ? original : nil } }
        public var value: SIMD4<Float> { didSet { original = oldValue == value ? original : nil } }
        fileprivate var original: JSONValue?

        public init(_ at: Float, _ value: SIMD4<Float>) { (self.at, self.value) = (at, value) }
        public init(_ at: Float, _ value: Float) { self.init(at, SIMD4(repeating: value)) }

        public static func == (left: Self, right: Self) -> Bool { left.at == right.at && left.value == right.value }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(at)
            hasher.combine(value)
        }
    }

    public var knots: [Knot] = []
    public var blend: field_blend = .smooth
    public var measure: field_measure = .value

    @unsafe package func record(in arena: RecordArena) -> field_response {
        let entries = knots.lazy.map { knot in field_knot(at: knot.at, value: knot.value) }.sorted { first, second in first.at < second.at }
        let rows = unsafe field_knot_rows(first: arena.buffer(entries), count: UInt32(entries.count), offset: 0)
        return unsafe field_response(knots: rows, blend: blend, measure: measure)
    }
}

public struct Following: Editable, Hashable, Sendable {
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

// --- [TRANSFORMS]

extension [FieldResponse.Knot] {
    public static func steps(from start: Float = 0, to end: Float = 1, segments: Int? = nil, placing position: (Float) -> Float = \.self, _ value: (Float) -> Float) -> Self {
        let count = end > start ? Swift.min(Int(field_rows_limit), Swift.max(1, segments ?? 8)) : 1
        return (0...count).map { step in
            let share = Float(step) / Float(count)
            return .init(position((1 - share) * start + share * end), value(share))
        }
    }
}

extension Following {
    public var inverted: Self { scaled(from: 1, to: 0) }
    package var answered: Field { Field(field_value(value: .one, least: 0, most: 1, unit: .one), .varying(\.value, following: self)) }

    public func scaled(from start: Double, to end: Double) -> Self {
        let (first, last) = (Float(start), Float(end))
        let isPlain = response.knots.isEmpty
        let knots: [FieldResponse.Knot] = isPlain ? [.init(0, first), .init(1, last)] : response.knots.map { knot in .init(knot.at, first + (last - first) * knot.value) }
        return Self(field, at: knots, blend: isPlain ? .linear : response.blend, measure: response.measure, lane: lane, reach: reach)
    }

    public func combined(_ operation: field_operation = .product, with other: Self) -> Self { Self(answered.combined(operation, with: other.answered)) }

    func held(to limits: ClosedRange<Double>) -> Self {
        let (least, most) = (SIMD4(repeating: Float(limits.lowerBound)), SIMD4(repeating: Float(limits.upperBound)))
        return with { following in
            following.response.knots = response.knots.map { knot in
                let held = knot.value.clamped(lowerBound: least, upperBound: most)
                return held == knot.value ? knot : .init(knot.at, held)
            }
        }
    }
}

// --- [DESIGNS]

extension FieldResponse {
    package func stated(lanes count: Int, includingDefaults: Bool = false) -> [String: JSONValue] {
        let points = knots.map { knot -> JSONValue in
            switch knot.original {
            case let original? where !includingDefaults: return original
            default: break
            }
            let lanes = knot.value.indices.prefix(max(count, 1)).map { JSONValue.stated(knot.value[$0]) }
            return .array([.stated(knot.at), lanes.dropFirst().allSatisfy { $0 == lanes[0] } ? lanes[0] : .array(lanes)])
        }
        return [
            "knots": !includingDefaults && points.isEmpty ? nil : .array(points), "blend": !includingDefaults && blend == .smooth ? nil : blend.stated,
            "measure": !includingDefaults && measure == .value ? nil : measure.stated
        ].compactMapValues(\.self)
    }
}

extension FieldResponse.Knot {
    fileprivate init(stated point: JSONValue, at place: String) throws(RenderingError) {
        func number(_ token: JSONValue, at path: String) throws(RenderingError) -> Float {
            let value = token.stated.map { Float($0) }.flatMap { $0.isFinite ? $0 : nil }
            return try RenderingError.require(value, or: .refused(.init(.malformed, at: path, stating: "A knot needs a finite number at \(path)")))
        }
        let stated = point.list.flatMap { list in list.count == 2 ? list : nil }
        let pair = try RenderingError.require(stated, or: .refused(.init(.malformed, at: place, stating: "A knot needs a position and an answer at \(place)")))
        let at = try number(pair[0], at: "\(place)[0]")
        let answer = pair[1]
        let ordinates = answer.list ?? [answer]
        try RenderingError.require((1...SIMD4<Float>.scalarCount).contains(ordinates.count), .malformed, at: "\(place)[1]", stating: "An answer needs one to four lanes")
        let lanes = try ordinates.enumerated().map { index, entry throws(RenderingError) in try number(entry, at: answer.list == nil ? "\(place)[1]" : "\(place)[1][\(index)]") }
        self.init(at, lanes.count == 1 ? SIMD4(repeating: lanes[0]) : SIMD4(lanes + Array(repeating: 0, count: SIMD4<Float>.scalarCount - lanes.count)))
        original = point
    }
}

extension Following: Codable {
    public init(from decoder: any Decoder) throws(any Error) { try self.init(JSONValue(from: decoder), by: DesignParts.of(decoder.userInfo), at: DesignParts.path(for: decoder.codingPath)) }

    package init(_ stated: JSONValue, by parts: DesignParts, at place: String = "") throws(RenderingError) {
        let path = DesignStep.inner("knots", of: place)
        let points = try RenderingError.require((stated["knots"] ?? .array([])).list, or: .refused(.init(.malformed, at: path, stating: "The knots at \(path) must be a list")))
        let knots = try points.enumerated().map { index, point throws(RenderingError) in try FieldResponse.Knot(stated: point, at: "\(path)[\(index)]") }
        let field = stated["field"]
        let source: Field = try parts.part(field ?? stated, at: field == nil ? place : DesignStep.inner("field", of: place))
        do throws(RenderingError) {
            self.init(
                source, at: knots, blend: try parts.choice("blend", of: stated) ?? .smooth, measure: try parts.choice("measure", of: stated) ?? .value,
                lane: try parts.choice("lane", of: stated) ?? .x, reach: try parts.choice("reach", of: stated) ?? .texel)
        } catch { throw error.under(place) }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try JSONValue.object(stated(by: DesignParts.of(encoder.userInfo), at: DesignParts.path(for: encoder.codingPath))).encode(to: encoder)
    }

    package func stated(by parts: DesignParts, lanes: Int = SIMD4<Float>.scalarCount, includingDefaults: Bool = false, at place: String = "") throws(RenderingError) -> [String: JSONValue] {
        let source = try RenderingError.catching(parts.stated(field), as: { (error: RenderingError) in error.under(DesignStep.inner("field", of: place)) })
        let answer: [String: JSONValue?] = [
            "field": source, "lane": !includingDefaults && lane == .x ? nil : lane.stated, "reach": !includingDefaults && reach == .texel ? nil : reach.stated,
            "follows": includingDefaults ? .bool(true) : nil
        ]
        return answer.compactMapValues(\.self).merging(response.stated(lanes: lanes, includingDefaults: includingDefaults)) { answer, _ in answer }
    }
}
