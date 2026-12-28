internal import Encoding
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldRecord: ListedRecord, Editable {}

public protocol FieldDesign: Hashable, Sendable { func field(over extent: SIMD2<Float>) -> Field }

public struct Field: Hashable, Sendable {
    private final class Node: Sendable {
        let record: AuthoredRecord
        let design: (any FieldDesign)?
        let digest: Int
        let moves = Mutex<Bool?>(nil)

        var designed: AnyHashable? { design.map { design in AnyHashable(design) } }

        init(_ record: AuthoredRecord, design: (any FieldDesign)? = nil) {
            var hasher = Hasher()
            hasher.combine(record.name)
            hasher.combine(record.bytes)
            hasher.combine(record.fields)
            self.record = record
            self.design = design
            hasher.combine(design.map { design in AnyHashable(design) })
            digest = hasher.finalize()
        }
    }

    private let node: Node

    package init(_ record: AuthoredRecord) { node = Node(record) }

    public init(_ design: some FieldDesign) { node = Node(design.field(over: .one).record, design: design) }

    public init<Record: FieldRecord & BitwiseCopyable>(_ record: Record, _ members: FieldMember<Record>...) { self.init(AuthoredRecord(record, members)) }

    package var record: AuthoredRecord { node.record }
    internal var design: (any FieldDesign)? { node.design }

    package func record(over extent: SIMD2<Float>) -> AuthoredRecord { node.design?.field(over: extent).record(over: extent) ?? node.record }

    public var refusals: [RenderingError.Refusal] { record.refusals }

    public var isMoving: Bool {
        node.moves.withLock { known in
            let moves = known ?? isEverMoving
            known = moves
            return moves
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.node === rhs.node || lhs.node.digest == rhs.node.digest && lhs.node.designed == rhs.node.designed && lhs.record == rhs.record }

    public func hash(into hasher: inout Hasher) { hasher.combine(node.digest) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension field_combination: FieldRecord {}
extension field_noise: FieldRecord {}
extension field_ornament: FieldRecord {}
extension field_picture: FieldRecord {}
extension field_pressing: FieldRecord {}
extension field_ramp: FieldRecord {}
extension field_scatter: FieldRecord {}
extension field_shape: FieldRecord {}
extension field_stroke: FieldRecord {}
extension field_time: FieldRecord {}
extension field_touches: FieldRecord {}
extension field_value: FieldRecord {}

extension Field: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).field(JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try DesignParts.of(encoder.userInfo).stated(self).encode(to: encoder) }
}

// --- [SOURCES]

extension Field {
    public static func value(_ value: SIMD4<Float>, unit: parameter_unit = parameter_unit_one) -> Self { Self(field_value(value: value, least: value.min(), most: value.max(), unit: unit)) }

    public static func value(_ value: Float, unit: parameter_unit = parameter_unit_one) -> Self { self.value(SIMD4(repeating: value), unit: unit) }

    public static func ramp(_ shape: field_ramp_shape = .linear, from start: SIMD3<Float>, to end: SIMD3<Float>, past: field_repeat = .held, basis: field_basis = .frame) -> Self {
        Self(field_ramp(shape: shape, past: past, basis: basis, start: .init(x: start.x, y: start.y, z: start.z), end: .init(x: end.x, y: end.y, z: end.z), along: 0))
    }

    public static func picture(
        _ picture: FieldPicture, at place: field_placement = .init(basis: .frame, origin: .init(), turn: .init()), extent: SIMD3<Float> = .zero, fit: picture_fit = .stretched,
        across: metal_wrap_mode_code = .clamp, down: metal_wrap_mode_code = .clamp, through: metal_wrap_mode_code = .clamp, sampling: field_sampling = .linear, layer: Float = 0,
        unit: parameter_unit = parameter_unit_one, scale: Float = 1, offset: Float = 0, lanes: Range<Int> = 0..<4, weight: Int? = nil, isStaggered: Bool = false, time: Double = 0
    ) -> Self {
        unsafe Self(
            field_picture(
                picture: .init(), place: place, extent: packed_float3(extent), sides: (across, down, through), fit: fit, sampling: sampling, texel: .zero, layer: layer, unit: unit, scale: scale,
                offset: offset, first: UInt32(lanes.lowerBound), lanes: UInt32(lanes.count), weight: weight.map { lane in UInt32(lane + 1) } ?? 0, staggered: isStaggered ? 1 : 0, time: Float(time)),
            .picture(picture, at: \.picture))
    }

    public static func shape(
        _ figures: [field_figure], picture: FieldPicture? = nil, at place: field_placement = .init(basis: .site, origin: .init(), turn: .init()), joined: Float = 0, depth: Int = 0
    ) -> Self {
        let record = unsafe field_shape(figures: .init(), picture: .init(), place: place, joined: joined, depth: UInt32(max(0, depth)))
        let pictures: [FieldMember<field_shape>] = unsafe picture.map { picture in unsafe [.picture(picture, at: \.picture)] } ?? []
        return unsafe Self(AuthoredRecord(record, [.rows(figures, at: \.figures)] + pictures))
    }

    public static func stroke(
        _ waypoints: [field_waypoint], reading: field_stroke_reading = .place, width: Float = 1, reach: Float = .infinity, corner: Float = 0.5, period: SIMD2<Float> = .zero
    ) -> Self {
        var stroke = unsafe field_stroke()
        unsafe (stroke.width, stroke.reach, stroke.corner, stroke.period, stroke.reading) = (width, reach, corner, period, reading)
        return unsafe Self(stroke, .rows(waypoints, at: \.waypoints))
    }

    public static func stroke(along stations: [field_branch_station], reading: field_stroke_reading = .place, width: Float = 1, reach: Float = .infinity) -> Self {
        stroke(stations.map(field_branch_waypoint), reading: reading, width: width, reach: reach)
    }
}

// --- [COMBINATIONS]

extension Field {
    public func combined(
        _ operation: field_operation, with other: Self, lanes: (first: field_lane, second: field_lane) = (.each, .each), share: Float = 1, softness: Float = 0, within mask: Self? = nil
    ) -> Self {
        let record = field_combination(
            operation: operation, first: 0, second: 0, mask: 0, first_lane: lanes.first, second_lane: lanes.second, mask_lane: .x, other: .zero, share: share, softness: softness)
        let masks: [FieldMember<field_combination>] = mask.map { mask in [.field(mask, at: \.mask)] } ?? []
        return Self(AuthoredRecord(record, [.field(self, at: \.first), .field(other, at: \.second)] + masks))
    }

    public var inverted: Self { .value(1).combined(.difference, with: self) }

    public func repeated(every length: Float, past: field_repeat = .repeated) -> Self {
        Self(field_ramp(shape: .linear, past: past, basis: .site, start: .init(), end: .init(x: length, y: 0, z: 0), along: 0), .field(self, at: \.along))
    }

    public func moved(by offset: Double = 0, pace: Double = 1, hold: Double = 0, period: Double = 0, returning: Bool = false) -> Self {
        Self(field_time(clock: 0, offset: Float(offset), pace: Float(pace), hold: Float(max(0, hold)), period: Float(max(0, period)), returning: returning ? 1 : 0), .field(self, at: \.clock))
    }
}
