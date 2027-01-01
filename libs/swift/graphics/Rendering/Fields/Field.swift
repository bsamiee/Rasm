public import Containers
internal import Encoding
public import ParametersLayout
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

        init(_ record: AuthoredRecord, design: (any FieldDesign)? = nil) {
            var hasher = Hasher()
            record.hash(into: &hasher)
            self.record = record
            self.design = design
            hasher.combine(design.map { design in AnyHashable(design) })
            digest = hasher.finalize()
        }

        var designed: AnyHashable? { design.map { design in AnyHashable(design) } }
    }

    private let node: Node

    public init(_ design: some FieldDesign) { node = Node(design.field(over: .one).record, design: design) }
    public init<Record: FieldRecord & BitwiseCopyable>(_ record: Record, _ members: FieldMember<Record>...) { self.init(AuthoredRecord(record, members, storage: Record.storage)) }
    package init(_ record: AuthoredRecord) { node = Node(record) }

    public var refusals: [RenderingError.Refusal] { record.refusals }

    public var isMoving: Bool {
        switch node.moves.withLock({ $0 }) {
        case let known?: return known
        case nil:
            let moves = isEverMoving
            node.moves.withLock { $0 = moves }
            return moves
        }
    }

    var identity: ObjectIdentifier { ObjectIdentifier(node) }
    package var record: AuthoredRecord { node.record }
    var design: (any FieldDesign)? { node.design }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        struct Pair: Hashable {
            let left: ObjectIdentifier
            let right: ObjectIdentifier
        }

        var pending: [(Node, Node)] = []
        var visited: Set<Pair> = []
        func matches(_ left: Node, _ right: Node) -> Bool {
            let pair = Pair(left: ObjectIdentifier(left), right: ObjectIdentifier(right))
            return left === right
                || left.digest == right.digest
                    && (!visited.insert(pair).inserted || left.designed == right.designed && left.record.matches(right.record) { first, second in pending.append((first.node, second.node)) })
        }
        return lhs.node === rhs.node || lhs.node.digest == rhs.node.digest && sequence(first: (lhs.node, rhs.node), next: { _ in pending.popLast() }).allSatisfy(matches)
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(node.digest) }

    package func record(over extent: SIMD2<Float>) -> AuthoredRecord {
        var visited: Set<Field> = []
        let chain = sequence(first: self) { field in visited.insert(field).inserted ? field.design?.field(over: extent) : nil }
        return chain.first { $0.design == nil }?.record ?? record.adding(.init(offset: -1, .refused(.init(.circular, at: record.name, stating: "\(record.name) refers to itself"))))
    }
}

// --- [SOURCES]

extension Field {
    public static func value(_ value: SIMD4<Float>, unit: parameter_unit = .one) -> Self { Self(field_value(value: value, least: value.min(), most: value.max(), unit: unit)) }
    public static func value(_ value: Float, unit: parameter_unit = .one) -> Self { self.value(SIMD4(repeating: value), unit: unit) }

    public static func ramp(_ shape: field_ramp_shape = .linear, from start: SIMD3<Float>, to end: SIMD3<Float>, past: field_repeat = .held, basis: field_basis = .frame) -> Self {
        Self(field_ramp(shape: shape, past: past, basis: basis, start: packed_float3(start), end: packed_float3(end), along: 0))
    }

    public static func picture(
        _ picture: FieldPicture, at place: field_placement = .init(basis: .frame, origin: .init(), turn: .init()), extent: SIMD3<Float> = .zero, fit: shading_picture_fit = .stretched,
        across: shading_texture_wrap = .clamp, down: shading_texture_wrap = .clamp, through: shading_texture_wrap = .clamp, sampling: field_sampling = .linear, texel: SIMD2<Float> = .zero,
        layer: Float = 0, unit: parameter_unit = .one, scale: Float = 1, offset: Float = 0, lanes: Range<Int> = 0..<SIMD4<Float>.scalarCount, weight: Int? = nil, isStaggered: Bool = false,
        time: Double = 0
    ) -> Self {
        let channels = SIMD4<Float>.zero.indices
        let width = Int128(lanes.upperBound) - Int128(lanes.lowerBound)
        let first = channels.contains(lanes.lowerBound) ? UInt32(lanes.lowerBound) : nil
        let count = (0...Int128(channels.count)).contains(width) ? UInt32(width) : nil
        let channel = weight.map { lane in channels.contains(lane) ? UInt32(lane + 1) : nil } ?? 0
        let record = unsafe field_picture(
            picture: .init(), place: place, extent: packed_float3(extent), sides: (across, down, through), fit: fit, sampling: sampling, texel: texel, layer: layer, unit: unit, scale: scale,
            offset: offset, first: first ?? 0, lanes: count ?? 0, weight: channel ?? 0, staggered: isStaggered ? 1 : 0, time: Float(time))
        let body = unsafe AuthoredRecord(record, [.picture(picture, at: \.picture)], storage: field_picture.storage)
        return switch (first, count, channel) {
        case (nil, _, _): unsafe Self(body, refusing: \field_picture.first, Int128(lanes.lowerBound), through: Double(channels.count - 1))
        case (_, nil, _): unsafe Self(body, refusing: \field_picture.lanes, width, through: Double(channels.count))
        case (_, _, nil): unsafe Self(body, refusing: \field_picture.weight, Int128(weight ?? 0), through: Double(channels.count - 1))
        default: Self(body)
        }
    }

    public static func shape(
        _ figures: [field_figure], picture: FieldPicture? = nil, at place: field_placement = .init(basis: .site, origin: .init(), turn: .init()), joined: Float = 0, depth: Int = 0
    ) -> Self {
        let last = field_limit.stack_depth.rawValue
        let held = min(UInt32(clamping: depth), last)
        let record = unsafe field_shape(figures: .init(), picture: .init(), place: place, joined: joined, depth: held)
        let pictures: [FieldMember<field_shape>] = unsafe picture.map { picture in unsafe [.picture(picture, at: \.picture)] } ?? []
        let body = unsafe AuthoredRecord(record, [.rows(figures, at: \.figures)] + pictures)
        return unsafe held == depth ? Self(body) : Self(body, refusing: \field_shape.depth, Int128(depth), through: Double(last))
    }

    private init<Record>(_ record: AuthoredRecord, refusing member: KeyPath<Record, UInt32>, _ value: Int128, through last: Double) {
        let name = MemoryLayout<Record>.place(of: member).flatMap(record.layout.name(at:)) ?? String(describing: member)
        let refusal = RenderingError.Refusal(.integer(value), outside: 0...last, at: "\(record.name).\(name)", titled: name)
        self.init(record.adding(.init(offset: -1, .refused(refusal))))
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
    public var inverted: Self { .value(1).combined(.difference, with: self) }

    public func combined(
        _ operation: field_operation, with other: Self, lanes: (first: field_lane, second: field_lane) = (.each, .each), share: Float = 1, softness: Float = 0, within mask: Self? = nil,
        maskLane: field_lane = .x
    ) -> Self {
        let record = field_combination(
            operation: operation, first: 0, second: 0, mask: 0, first_lane: lanes.first, second_lane: lanes.second, mask_lane: maskLane, other: .zero, share: share, softness: softness)
        let masks: [FieldMember<field_combination>] = mask.map { mask in [.field(mask, at: \.mask)] } ?? []
        return Self(AuthoredRecord(record, [.field(self, at: \.first), .field(other, at: \.second)] + masks))
    }

    public func repeated(every length: Float, past: field_repeat = .repeated) -> Self {
        Self(field_ramp(shape: .linear, past: past, basis: .site, start: .init(), end: .init(x: length, y: 0, z: 0), along: 0), .field(self, at: \.along))
    }

    public func moved(by offset: Double = 0, pace: Double = 1, hold: Double = 0, period: Double = 0, returning: Bool = false) -> Self {
        Self(field_time(clock: 0, offset: Float(offset), pace: Float(pace), hold: Float(hold), period: Float(period), returning: returning ? 1 : 0), .field(self, at: \.clock))
    }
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
