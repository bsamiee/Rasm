package import Containers
package import Foundation
internal import MemberwiseInit
internal import OrderedCollections
package import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

private struct FieldRefusal: Error {
    let cause: field_refusal
    var field: Field? = nil
    var reason: UInt32 = 0
    var entry: UInt32 = 0
    var part: UInt32 = 0

    var error: RenderingError {
        let kind: RenderingError.Refusal.Reason =
            switch cause {
            case .type: .unknown
            case .order: .circular
            case .record: .invalid
            case .steps, .places, .list, .visits, .capacity: .unfit
            case .none, .distribution, .picture, .memory: .missing
            }
        let stated: [(name: String, number: UInt32)] = [("reason", reason), ("entry", entry), ("part", part)]
        let facts: [String] = stated.compactMap { (fact: (name: String, number: UInt32)) -> String? in fact.number > 0 ? "\(fact.name) \(fact.number)" : nil }
        let meaning: String = cause.meaning ?? "No memory was left to lower the fields"
        let message: String = facts.isEmpty ? meaning : "\(meaning): \(facts.joined(separator: ", "))"
        return .refused(.init(kind, at: field?.record.name, stating: message))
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

    fileprivate func type(of record: AuthoredRecord) throws(RenderingError) -> UInt32 {
        switch Self.kinds[record.name] ?? names[record.name] {
        case let type?: return type
        case nil: throw FieldRefusal(cause: .type, field: Field(record)).error
        }
    }
}

package struct FieldMeasurement: Equatable, Sendable {
    package let field: Field
    package let measure: field_measure
    package let distribution: Data

    package init(_ field: Field, _ measure: field_measure, distribution: Data) { (self.field, self.measure, self.distribution) = (field, measure, distribution) }
}

struct FieldShare: Hashable, Sendable {
    let field: Field
    let measure: field_measure
    var extent: SIMD2<Float>
}

@MemberwiseInit(.package) package struct FieldConditions: Editable, Equatable, Sendable {
    package var extent: SIMD2<Float> = .zero
    package var time: Double = 0
    package var shutter: Double = 0
    package var measurements: [FieldMeasurement] = []
    package var prepared: [Field: Field] = [:]
    package var content: FieldPicture? = nil
    package var delay: Double = 0
    package var isSketched: Bool = false

    private var clock: Field? { delay == 0 ? nil : Field(field_time(clock: 0, offset: Float(delay), pace: 1, hold: 0, period: 0, returning: 0)) }

    fileprivate func shown(_ record: AuthoredRecord) -> AuthoredRecord { content.map(record.showing) ?? record }

    fileprivate func record(of field: Field) -> AuthoredRecord {
        let record = shown((prepared[field] ?? field).record(over: extent))
        return clock.map { clock in field == clock ? record : record.timed(by: clock) } ?? record
    }

    fileprivate func eased(after refusal: FieldRefusal, preparing prepare: (Field) throws(RenderingError) -> Field?) throws(RenderingError) -> Self? {
        switch (refusal.cause, refusal.field) {
        case (.steps, let field?), (.places, let field?): return try prepared[field] == nil ? prepare(field).map { picture in with { eased in eased.prepared[field] = picture } } : nil
        case (.distribution, let field?):
            let share = field_measure(rawValue: refusal.reason).map { measure in FieldShare(field: field, measure: measure, extent: extent) }
            let isKnown = measurements.contains { held in held.field == field && held.measure == share?.measure }
            return try (isKnown ? nil : share).flatMap { share throws(RenderingError) in
                try (isSketched ? share.blank : share.measurement()).map { measurement in with { eased in eased.measurements.append(measurement) } }
            }
        case (_, _): return nil
        }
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
    fileprivate let lists: [[(type: UInt32, record: AuthoredRecord)]]
    fileprivate let fields: [(type: UInt32, record: AuthoredRecord)]
    fileprivate let order: OrderedSet<Field>
    fileprivate let pictures: OrderedSet<FieldPicture>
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

// --- [LISTS]

extension FieldLists {
    package init(stating lists: [[(type: UInt32, record: AuthoredRecord)]], under conditions: FieldConditions = .init(), types: FieldTypes = .shared) throws(RenderingError) {
        let records = lists.flatMap { list in list.map { entry in entry.record } }
        let order = conditions.order(of: records.flatMap(\.reads))
        let fields = try order.map(conditions.record(of:)).map { record throws(RenderingError) in (type: try types.type(of: record), record: record) }
        self.init(lists: lists, fields: fields, order: order, pictures: OrderedSet((fields.map { entry in entry.record } + records).flatMap(\.pictures)))
    }

    @safe package func withNodes<Value>(_ read: (FieldNodes) -> Value) -> Value {
        let writer = RecordWriter(order: order, pictures: pictures)
        let nodes = unsafe ([fields] + lists).map { list in
            let written = unsafe list.map { entry in unsafe writer.node(entry.record, type: entry.type) }
            return unsafe (first: writer.arena.list(written).map { first in unsafe UnsafePointer(first) }, count: written.count)
        }
        return withExtendedLifetime(writer) { unsafe read(FieldNodes(fields: nodes[0], lists: Array(nodes.dropFirst()), writer: writer)) }
    }
}

// --- [RECORDS]

private struct RecordWriter {
    let arena = RecordArena()
    let order: OrderedSet<Field>
    let pictures: OrderedSet<FieldPicture>

    func number(of field: Field) -> UInt32 { order.firstIndex(of: field).map { index in UInt32(index + 1) } ?? 0 }

    @unsafe func node(_ record: AuthoredRecord, type: UInt32) -> field_node {
        let controls = unsafe record.members.compactMap { member in unsafe control(member) }
        return unsafe field_node(type: type, control_count: UInt32(controls.count), record: UnsafeRawPointer(written(record)), controls: arena.list(controls))
    }

    @unsafe private func written(_ record: AuthoredRecord) -> UnsafeMutableRawPointer {
        let bytes = unsafe arena.copy(record.bytes)
        record.members.forEach { member in
            switch member.content {
            case .following: ()
            case .field(let field): unsafe bytes.storeBytes(of: number(of: field), toByteOffset: member.offset, as: UInt32.self)
            case .picture(let picture): unsafe bytes.storeBytes(of: slot(of: picture), toByteOffset: member.offset, as: field_picture_slot.self)
            case .rows(let rows, let count):
                let first = unsafe count == 0 ? nil : UnsafePointer(arena.copy(rows.bytes).assumingMemoryBound(to: field_knot.self))
                unsafe bytes.storeBytes(of: field_knot_rows(first: first, count: UInt32(count), offset: 0), toByteOffset: member.offset, as: field_knot_rows.self)
            }
        }
        return unsafe bytes
    }

    @unsafe private func control(_ member: AuthoredRecord.Member) -> field_control? {
        switch member.content {
        case .field, .picture, .rows: return nil
        case .following(let following, let lanes, let scalar):
            let response = following.response
            let knots = response.knots.map { knot in field_knot(at: knot.at, value: knot.value) }
            let rows = unsafe field_knot_rows(first: arena.list(knots).map { first in unsafe UnsafePointer(first) }, count: UInt32(knots.count), offset: 0)
            return unsafe field_control(
                response: field_response(knots: rows, blend: response.blend, measure: response.measure), field: number(of: following.field), lane: following.lane, reach: following.reach,
                offset: UInt32(member.offset), lanes: UInt32(lanes), scalar: scalar, rows: member.row.map { row in UInt32(row.list + 1) } ?? 0, row: member.row.map { row in UInt32(row.index) } ?? 0,
                least: 0, most: 0)
        }
    }

    @unsafe private func slot(of picture: FieldPicture) -> field_picture_slot {
        let token = unsafe picture.source == .content ? nil : pictures.firstIndex(of: picture).flatMap { index in unsafe UnsafeMutableRawPointer(bitPattern: index + 1) }
        return unsafe field_picture_slot(texture: token, path: nil, content: picture.holds, form: picture.form, slot: 0)
    }

    @unsafe func picture(in slot: field_picture_slot) -> FieldPicture? { unsafe slot.texture.map { token in pictures[Int(bitPattern: token) - 1] } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field {
    package var readsContent: Bool { FieldConditions().order(of: [self]).contains { field in field.record.pictures.contains { picture in picture.source == .content } } }

    var isEverMoving: Bool { (try? AuthoredRecord(UInt32.zero, [.field(self, at: \.self)]).lowered(under: FieldConditions(isSketched: true)))?.isMoving == true }

    var isMeasurable: Bool {
        FieldConditions().order(of: [self]).allSatisfy { field in
            field.record.pictures.allSatisfy { picture in
                switch picture.source {
                case .texture, .file, .image: true
                case .content, .made: false
                }
            }
        }
    }

    @unsafe package func made(by build: (UnsafeRawPointer, UnsafeMutableRawPointer?) -> field_made) -> Data? {
        FieldLists(lists: [[(type: 0, record: record)]], fields: [], order: [], pictures: []).withNodes { nodes in
            let written = unsafe nodes.lists[0].first.unsafelyUnwrapped.pointee.record
            let needed = unsafe build(written, nil)
            var rows = Data(count: needed.reason == 0 ? needed.bytes : 0)
            _ = unsafe rows.withUnsafeMutableBytes { bytes in unsafe bytes.baseAddress.map { first in unsafe build(written, first) } }
            return needed.reason == 0 ? rows : nil
        }
    }
}

// --- [LOWERING]

extension AuthoredRecord {
    fileprivate func timed(by clock: Field) -> Self {
        unsafe timed(by: clock, at: \field_noise.clock).timed(by: clock, at: \field_scatter.clock).timed(by: clock, at: \field_time.clock).timed(by: clock, at: \field_touches.clock)
    }

    private func timed<Record: BitwiseCopyable>(by clock: Field, at place: KeyPath<Record, UInt32>) -> Self {
        let isTimed = name == String(describing: Record.self) && !members.contains { member in member.offset == MemoryLayout<Record>.place(of: place) }
        return isTimed ? adding(FieldMember.field(clock, at: place)) : self
    }

    package func lowered(
        behind heading: Self? = nil, under conditions: FieldConditions = .init(), types: FieldTypes = .shared,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> LoweredRecord {
        let whole = conditions.shown(heading.map { heading in heading.followed(by: self) } ?? self)
        let lists = try FieldLists(stating: [[(type: 0, record: whole)]], under: conditions, types: types)
        let start = heading.map { heading in RecordArena.aligned(heading.bytes.count) } ?? 0
        switch lists.withNodes({ nodes in unsafe whole.lowered(from: start, through: nodes, under: conditions, types: types) }) {
        case .success(let lowered): return lowered
        case .failure(let refusal):
            switch try conditions.eased(after: refusal, preparing: prepare) {
            case nil: throw refusal.error
            case let eased?: return try lowered(behind: heading, under: eased, types: types, preparing: prepare)
            }
        }
    }

    @unsafe private func lowered(from start: Int, through nodes: FieldNodes, under conditions: FieldConditions, types: FieldTypes) -> Result<LoweredRecord, FieldRefusal> {
        let (writer, own) = unsafe (nodes.writer, nodes.lists[0].first.unsafelyUnwrapped.pointee)
        let (arena, record) = unsafe (writer.arena, UnsafeMutableRawPointer(mutating: own.record))
        let results = OrderedSet(
            members.compactMap { member -> Field? in
                switch member.content {
                case .field(let field): field
                case .following, .picture, .rows: nil
                }
            })
        let measurements = unsafe conditions.measurements.compactMap { measurement in
            unsafe writer.order.contains(measurement.field)
                ? field_measurement(
                    field: writer.number(of: measurement.field), measure: measurement.measure, distribution: arena.copy(measurement.distribution).assumingMemoryBound(to: field_distribution.self))
                : nil
        }
        var graph = unsafe field_graph(
            fields: nodes.fields.first, field_count: nodes.fields.count, controls: own.controls, control_count: Int(own.control_count), results: arena.list(results.map(writer.number(of:))),
            result_count: results.count, added: types.added(), added_count: types.count, measurements: arena.list(measurements), measurement_count: measurements.count, extent: conditions.extent,
            time: Float(conditions.time), shutter: Float(conditions.shutter))
        let lists = unsafe lists(in: record)

        func lower(into chain: UnsafeMutableRawPointer?, _ slots: UnsafeMutablePointer<field_picture_slot>?, sized: field_lowered? = nil) -> Result<field_lowered, FieldRefusal> {
            var storage = unsafe field_storage(
                record: record, lists: arena.list(lists), list_count: lists.count, bytes: chain, capacity: Int(sized?.bytes ?? 0), pictures: slots, picture_capacity: Int(sized?.pictures ?? 0))
            let lowered = unsafe field_graph_lower(&graph, &storage)
            let field = lowered.field == 0 ? nil : writer.order[Int(lowered.field) - 1]
            return lowered.refusal == .none ? .success(lowered) : .failure(FieldRefusal(cause: lowered.refusal, field: field, reason: lowered.reason, entry: lowered.entry, part: lowered.part))
        }
        return lower(into: nil, nil).flatMap { sized -> Result<LoweredRecord, FieldRefusal> in
            let chain = unsafe arena.room(Int(sized.bytes))
            let slots = unsafe arena.room(Int(sized.pictures) * MemoryLayout<field_picture_slot>.stride).bindMemory(to: field_picture_slot.self, capacity: Int(sized.pictures))
            return unsafe lower(into: chain, slots, sized: sized).map { lowered -> LoweredRecord in
                let numbered = unsafe UnsafeBufferPointer(start: slots, count: Int(lowered.pictures)).compactMap { slot in unsafe writer.picture(in: slot) }
                let bound = OrderedSet(numbered).union(pictures.filter { picture in picture.source != .content })
                let laid = unsafe packed(record, from: start, answering: results, pictures: bound)
                return unsafe LoweredRecord(
                    heading: laid.prefix(start), bytes: Data(laid.dropFirst(start)), chain: Data(bytes: chain, count: Int(lowered.bytes)), pictures: bound.elements, reach: Double(lowered.reach),
                    isMoving: lowered.moving != 0 || bound.contains(where: \.isMoving), readsContent: lowered.content != 0 || pictures.contains { picture in picture.source == .content })
            }
        }
    }

    @unsafe private func lists(in record: UnsafeMutableRawPointer) -> [field_list] {
        unsafe members.compactMap { member in
            switch member.content {
            case .rows(let rows, let count) where count > 0:
                unsafe field_list(
                    rows: record.load(fromByteOffset: member.offset, as: UnsafeMutableRawPointer.self), place: UInt32(member.offset + 1), count: UInt32(count), size: UInt32(rows.bytes.count / count),
                    reserved: 0)
            case .field, .following, .picture, .rows: nil
            }
        }
    }

    @unsafe private func packed(_ record: UnsafeMutableRawPointer, from start: Int, answering results: OrderedSet<Field>, pictures: OrderedSet<FieldPicture>) -> Data {
        func number<Entry: Hashable>(_ entry: Entry, in entries: OrderedSet<Entry>) -> UInt32 { entries.firstIndex(of: entry).map { index in UInt32(index + 1) } ?? 0 }
        return unsafe members.reduce(into: Data(bytes: record, count: bytes.count)) { data, member in
            switch member.content {
            case .following: ()
            case .field(let field): data.store(number(field, in: results), at: member.offset)
            case .picture(let picture):
                unsafe data.store(field_picture_slot(texture: nil, path: nil, content: picture.holds, form: picture.form, slot: number(picture, in: pictures)), at: member.offset)
            case .rows(let rows, let count):
                let first = unsafe record.load(fromByteOffset: member.offset, as: UnsafeRawPointer?.self)
                data.append(Data(count: RecordArena.aligned(data.count) - data.count))
                unsafe data.store(field_knot_rows(first: nil, count: UInt32(count), offset: UInt32(data.count - (member.offset < start ? 0 : start))), at: member.offset)
                unsafe first.map { first in unsafe data.append(Data(bytes: first, count: rows.bytes.count)) }
            }
        }
    }
}
