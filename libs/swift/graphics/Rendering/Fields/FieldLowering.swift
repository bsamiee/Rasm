package import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct FieldRefusal: Error, Equatable {
    public let cause: field_refusal
    public let field: Field?
    public let reason: UInt32
    public let entry: UInt32
    public let part: UInt32

    package var overflowing: Field? {
        switch cause {
        case .steps, .places: field
        case .none, .type, .order, .record, .list, .distribution, .picture, .visits, .capacity, .memory: nil
        }
    }
}

@safe package struct FieldTypes: Sendable {
    package static let shared = unsafe Self(count: 0) { nil }

    private static let kinds: [String: UInt32] = Dictionary(
        uniqueKeysWithValues: (1..<field_kind.added.rawValue).compactMap { number in field_kind(rawValue: number).map { kind in unsafe (String(cString: field_kind_type(kind).pointee.name), number) } }
    )

    @unsafe fileprivate let added: @Sendable () -> UnsafePointer<field_type>?
    fileprivate let count: Int
    private let names: [String: UInt32]

    @unsafe package init(count: Int, added: @escaping @Sendable () -> UnsafePointer<field_type>?) {
        unsafe self.added = added
        self.count = count
        names = unsafe Dictionary(
            uniqueKeysWithValues: UnsafeBufferPointer(start: added(), count: count).enumerated().map { index, type in unsafe (String(cString: type.name), field_kind.added.rawValue + UInt32(index)) })
    }

    fileprivate func type(of field: Field, under conditions: FieldConditions) throws(FieldRefusal) -> UInt32 {
        let name = conditions.record(of: field).name
        switch Self.kinds[name] ?? names[name] {
        case let type?: return type
        case nil: throw FieldRefusal(cause: .type, field: field, reason: 0, entry: 0, part: 0)
        }
    }
}

package struct FieldMeasurement: Equatable, Sendable {
    package let field: Field
    package let measure: field_measure
    package let distribution: Data

    package init(_ field: Field, _ measure: field_measure, distribution: Data) { (self.field, self.measure, self.distribution) = (field, measure, distribution) }
}

@MemberwiseInit(.package) package struct FieldConditions: Equatable, Sendable {
    package var extent: SIMD2<Float> = .zero
    package var time: Double = 0
    package var shutter: Double = 0
    package var measurements: [FieldMeasurement] = []
    package var prepared: [Field: Field] = [:]
    package var content: FieldPicture? = nil
    package var delay: Double = 0

    private var clock: Field? { delay == 0 ? nil : Field(field_time(clock: 0, offset: Float(delay), pace: 1, hold: 0, period: 0, returning: 0)) }

    fileprivate func shown(_ record: AuthoredRecord) -> AuthoredRecord { content.map(record.showing) ?? record }

    fileprivate func record(of field: Field) -> AuthoredRecord {
        let record = shown((prepared[field] ?? field).record(over: extent))
        return clock.map { clock in field == clock ? record : record.timed(by: clock) } ?? record
    }

    fileprivate func order(of roots: [Field]) -> OrderedSet<Field> {
        func visit(_ field: Field, _ order: inout OrderedSet<Field>) {
            switch order.contains(field) {
            case true: ()
            case false:
                record(of: field).reads.forEach { read in visit(read, &order) }
                order.append(field)
            }
        }
        return roots.reduce(into: []) { order, root in visit(root, &order) }
    }
}

package struct FieldLists: Sendable {
    private let lists: [[(type: UInt32, record: AuthoredRecord)]]
    private let fields: [(type: UInt32, record: AuthoredRecord)]
    private let numbers: [Field: UInt32]
    private let pictures: OrderedSet<FieldPicture>

    package init(_ lists: [[(type: UInt32, record: AuthoredRecord)]], under conditions: FieldConditions = .init(), types: FieldTypes = .shared) throws(FieldRefusal) {
        let records = lists.flatMap { list in list.map { entry in entry.record } }
        let order = conditions.order(of: records.flatMap(\.reads))
        self.lists = lists
        fields = try order.map { field throws(FieldRefusal) in (type: try types.type(of: field, under: conditions), record: conditions.record(of: field)) }
        numbers = AuthoredRecord.numbered(order)
        pictures = OrderedSet((fields.map { entry in entry.record } + records).flatMap(\.pictures))
    }

    @safe package func withNodes<Value>(_ read: (FieldNodes) -> Value) -> Value {
        let writer = RecordWriter(numbers: numbers, pictures: pictures)
        let nodes = unsafe ([fields] + lists).map { list in
            let written = unsafe list.map { entry in unsafe writer.node(entry.record, type: entry.type) }
            return unsafe (first: writer.arena.list(written).map { first in unsafe UnsafePointer(first) }, count: written.count)
        }
        return withExtendedLifetime(writer) { unsafe read(FieldNodes(fields: nodes[0], lists: Array(nodes.dropFirst()), writer: writer)) }
    }
}

@unsafe package struct FieldNodes {
    package let fields: (first: UnsafePointer<field_node>?, count: Int)
    package let lists: [(first: UnsafePointer<field_node>?, count: Int)]
    fileprivate let writer: RecordWriter

    package func picture(in slot: field_picture_slot) -> FieldPicture? { unsafe writer.picture(in: slot) }
}

package struct LoweredRecord: Equatable, Sendable {
    package let heading: Data
    package let bytes: Data
    package let chain: Data
    package let pictures: [FieldPicture]
    package let reach: Double
    package let isMoving: Bool
    package let readsContent: Bool

    package func heading<Heading: BitwiseCopyable>(as _: Heading.Type) -> Heading { unsafe heading.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Heading.self) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOWERING]

extension Field {
    package var readsContent: Bool { FieldConditions().order(of: [self]).contains { field in field.record.pictures.contains { picture in picture.source == .content } } }

    internal var isEverMoving: Bool {
        let root = AuthoredRecord(UInt32.zero, [.field(self, at: \.self)])
        return switch Result(catching: { () throws(FieldRefusal) in try root.lowered() }) {
        case .success(let lowered): lowered.isMoving
        case .failure: false
        }
    }
}

extension Field {
    @unsafe package func made(by build: (UnsafeRawPointer, UnsafeMutableRawPointer?) -> field_made) -> Data? {
        let writer = RecordWriter(numbers: [:], pictures: [])
        return withExtendedLifetime(writer) {
            let written = unsafe writer.written(record, numbers: [:])
            let needed = unsafe build(written, nil)
            var rows = Data(count: needed.reason == 0 ? needed.bytes : 0)
            _ = unsafe rows.withUnsafeMutableBytes { bytes in unsafe bytes.baseAddress.map { first in unsafe build(written, first) } }
            return needed.reason == 0 ? rows : nil
        }
    }
}

extension AuthoredRecord {
    fileprivate func timed(by clock: Field) -> Self {
        unsafe timed(by: clock, at: \field_noise.clock).timed(by: clock, at: \field_scatter.clock).timed(by: clock, at: \field_time.clock).timed(by: clock, at: \field_touches.clock)
    }

    private func timed<Record: BitwiseCopyable>(by clock: Field, at place: KeyPath<Record, UInt32>) -> Self {
        name == String(describing: Record.self) && !members.contains { member in member.offset == MemoryLayout<Record>.place(of: place) } ? adding(FieldMember.field(clock, at: place)) : self
    }

    package func lowered(behind heading: Self, under conditions: FieldConditions = .init(), types: FieldTypes = .shared) throws(FieldRefusal) -> LoweredRecord {
        try conditions.shown(heading.followed(by: self)).lowered(from: RecordArena.aligned(heading.bytes.count), under: conditions, types: types)
    }

    package func lowered(under conditions: FieldConditions = .init(), types: FieldTypes = .shared) throws(FieldRefusal) -> LoweredRecord {
        try conditions.shown(self).lowered(from: 0, under: conditions, types: types)
    }

    private func lowered(from start: Int, under conditions: FieldConditions, types: FieldTypes) throws(FieldRefusal) -> LoweredRecord {
        let (results, controls) = (OrderedSet(fields), self.controls)
        let order = conditions.order(of: reads)
        let records = order.map(conditions.record(of:))
        let writer = RecordWriter(numbers: Self.numbered(order), pictures: OrderedSet(records.flatMap(\.pictures) + pictures))
        let nodes = try unsafe order.map { field throws(FieldRefusal) in unsafe writer.node(conditions.record(of: field), type: try types.type(of: field, under: conditions)) }
        let measurements = unsafe conditions.measurements.compactMap { measurement in
            unsafe writer.numbers[measurement.field].map { number in
                unsafe field_measurement(field: number, measure: measurement.measure, distribution: writer.arena.copy(measurement.distribution).assumingMemoryBound(to: field_distribution.self))
            }
        }
        var graph = unsafe field_graph(
            fields: writer.arena.list(nodes), field_count: nodes.count, controls: writer.arena.list(writer.controls(controls)), control_count: controls.count,
            results: writer.arena.list(results.compactMap { field in writer.numbers[field] }), result_count: results.count, added: types.added(), added_count: types.count,
            measurements: writer.arena.list(measurements), measurement_count: measurements.count, extent: conditions.extent, time: Float(conditions.time), shutter: Float(conditions.shutter))
        let record = unsafe writer.written(self, numbers: Self.numbered(results))
        let lists = unsafe lists(in: record)

        func lower(into chain: UnsafeMutableRawPointer?, _ slots: UnsafeMutablePointer<field_picture_slot>?, sized: field_lowered? = nil) throws(FieldRefusal) -> field_lowered {
            var storage = unsafe field_storage(
                record: record, lists: writer.arena.list(lists), list_count: lists.count, bytes: chain, capacity: Int(sized?.bytes ?? 0), pictures: slots, picture_capacity: Int(sized?.pictures ?? 0))
            let lowered = unsafe field_graph_lower(&graph, &storage)
            return switch lowered.refusal {
            case .none: lowered
            case let cause: throw FieldRefusal(cause: cause, field: lowered.field == 0 ? nil : order[Int(lowered.field) - 1], reason: lowered.reason, entry: lowered.entry, part: lowered.part)
            }
        }
        let sized = try lower(into: nil, nil)
        let chain = unsafe writer.arena.room(Int(sized.bytes))
        let slots = unsafe writer.arena.room(Int(sized.pictures) * MemoryLayout<field_picture_slot>.stride).bindMemory(to: field_picture_slot.self, capacity: Int(sized.pictures))
        let lowered = try unsafe lower(into: chain, slots, sized: sized)
        let numbered = unsafe UnsafeBufferPointer(start: slots, count: Int(lowered.pictures)).compactMap { slot in unsafe writer.picture(in: slot) }
        let bound = OrderedSet(numbered).union(pictures.filter { picture in picture.source != .content })
        let laid = unsafe packed(record, from: start, pictures: bound)
        return unsafe LoweredRecord(
            heading: laid.prefix(start), bytes: Data(laid.dropFirst(start)), chain: Data(bytes: chain, count: Int(lowered.bytes)), pictures: bound.elements, reach: Double(lowered.reach),
            isMoving: lowered.moving != 0 || bound.contains(where: \.isMoving), readsContent: lowered.content != 0 || pictures.contains { picture in picture.source == .content })
    }

    private var fields: [Field] {
        members.compactMap { member in
            switch member.content {
            case .field(let field): field
            case .following, .picture, .rows: nil
            }
        }
    }

    fileprivate static func numbered(_ fields: OrderedSet<Field>) -> [Field: UInt32] { Dictionary(uniqueKeysWithValues: zip(fields, UInt32(1)...)) }

    @unsafe private func lists(in record: UnsafeMutableRawPointer) -> [field_list] {
        unsafe members.compactMap { member in
            switch member.content {
            case .rows(let rows, let count) where count > 0:
                unsafe field_list(
                    rows: record.load(fromByteOffset: member.offset, as: UnsafeMutableRawPointer.self), place: UInt32(member.offset + 1), count: UInt32(count),
                    size: UInt32(rows.bytes.count / count), reserved: 0)
            case .field, .following, .picture, .rows: nil
            }
        }
    }

    @unsafe private func packed(_ record: UnsafeMutableRawPointer, from start: Int, pictures: OrderedSet<FieldPicture>) -> Data {
        unsafe members.reduce(into: Data(bytes: record, count: bytes.count)) { data, member in
            switch member.content {
            case .field, .following: ()
            case .picture(let picture):
                unsafe data.store(
                    field_picture_slot(texture: nil, path: nil, content: picture.holds, form: picture.form, slot: UInt32(pictures.firstIndex(of: picture).map { index in index + 1 } ?? 0)),
                    at: member.offset)
            case .rows(let rows, let count):
                let first = unsafe record.load(fromByteOffset: member.offset, as: UnsafeRawPointer?.self)
                data.append(Data(count: RecordArena.aligned(data.count) - data.count))
                unsafe data.store(field_knot_rows(first: nil, count: UInt32(count), offset: UInt32(data.count - (member.offset < start ? 0 : start))), at: member.offset)
                unsafe first.map { first in unsafe data.append(Data(bytes: first, count: rows.bytes.count)) }
            }
        }
    }
}

// --- [RECORDS]

private struct RecordWriter {
    let arena = RecordArena()
    let numbers: [Field: UInt32]
    let pictures: OrderedSet<FieldPicture>

    @unsafe func written(_ record: AuthoredRecord, numbers: [Field: UInt32]) -> UnsafeMutableRawPointer {
        let bytes = unsafe arena.copy(record.bytes)
        record.members.forEach { member in
            switch member.content {
            case .following: ()
            case .field(let field): unsafe bytes.storeBytes(of: numbers[field] ?? 0, toByteOffset: member.offset, as: UInt32.self)
            case .picture(let picture): unsafe bytes.storeBytes(of: slot(of: picture), toByteOffset: member.offset, as: field_picture_slot.self)
            case .rows(let rows, let count):
                let first = unsafe count == 0 ? nil : UnsafePointer(arena.copy(rows.bytes).assumingMemoryBound(to: field_knot.self))
                unsafe bytes.storeBytes(of: field_knot_rows(first: first, count: UInt32(count), offset: 0), toByteOffset: member.offset, as: field_knot_rows.self)
            }
        }
        return unsafe bytes
    }

    @unsafe func controls(_ members: [AuthoredRecord.Member]) -> [field_control] {
        unsafe members.compactMap { member -> field_control? in
            switch member.content {
            case .field, .picture, .rows: return nil
            case .following(let following, let lanes, let scalar):
                let response = following.response
                let knots = response.knots.map { knot in field_knot(at: knot.at, value: knot.value) }
                let rows = unsafe field_knot_rows(first: arena.list(knots).map { first in unsafe UnsafePointer(first) }, count: UInt32(knots.count), offset: 0)
                return unsafe field_control(
                    response: field_response(knots: rows, blend: response.blend, measure: response.measure), field: numbers[following.field] ?? 0, lane: following.lane, reach: following.reach,
                    offset: UInt32(member.offset), lanes: UInt32(lanes), scalar: scalar, rows: member.row.map { row in UInt32(row.list + 1) } ?? 0, row: member.row.map { row in UInt32(row.index) } ?? 0)
            }
        }
    }

    @unsafe func node(_ record: AuthoredRecord, type: UInt32) -> field_node {
        let controls = record.controls
        return unsafe field_node(type: type, control_count: UInt32(controls.count), record: written(record, numbers: numbers), controls: arena.list(self.controls(controls)))
    }

    @unsafe private func slot(of picture: FieldPicture) -> field_picture_slot {
        let token = unsafe picture.source == .content ? nil : pictures.firstIndex(of: picture).flatMap { index in unsafe UnsafeMutableRawPointer(bitPattern: index + 1) }
        return unsafe field_picture_slot(texture: token, path: nil, content: picture.holds, form: picture.form, slot: 0)
    }

    @unsafe func picture(in slot: field_picture_slot) -> FieldPicture? { unsafe slot.texture.map { token in pictures[Int(bitPattern: token) - 1] } }
}
