package import Containers
internal import Encoding
package import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import ParametersLayout
internal import SchedulingLayout
package import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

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

    func dependencies(of roots: [Field]) throws(RenderingError) -> OrderedDictionary<Field, AuthoredRecord> {
        var order: OrderedDictionary<Field, AuthoredRecord> = [:]
        var active: Set<Field> = []
        var visits = roots.reversed().map { (field: $0, record: Optional<AuthoredRecord>.none) }
        while let (field, resolved) = visits.popLast() {
            switch resolved {
            case let record?:
                active.remove(field)
                order[field] = record
            case nil where order[field] == nil:
                let record = record(of: field)
                try RenderingError.require(active.insert(field).inserted, .circular, at: record.name, stating: "\(record.name) refers to itself")
                visits.append((field, record))
                visits.append(contentsOf: record.reads.reversed().map { ($0, nil) })
            case nil: continue
            }
        }
        return order
    }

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
}

package struct FieldLists: Sendable {
    fileprivate let lists: [[(type: UInt32, record: AuthoredRecord)]]
    fileprivate let fields: [(type: UInt32, record: AuthoredRecord)]
    fileprivate let order: OrderedSet<Field>
    fileprivate let pictures: OrderedSet<FieldPicture>
}

extension FieldLists {
    package init(stating lists: [[(type: UInt32, record: AuthoredRecord)]], under conditions: FieldConditions = .init(), types: FieldTypes = .shared) throws(RenderingError) {
        let shown = lists.map { list in list.map { (type: $0.type, record: conditions.shown($0.record)) } }
        let records = shown.flatMap { $0.map(\.record) }
        let found = try conditions.dependencies(of: records.flatMap(\.reads))
        let fields = try found.values.map { record throws(RenderingError) in (type: try types.type(of: record), record: record) }
        let all = Array(found.values) + records
        let pictures = OrderedSet(all.flatMap(\.pictures))
        try Self.fit(pictures.count, stride: unsafe MemoryLayout<field_picture_slot>.stride)
        try ([fields.count] + shown.map(\.count)).encodeEach { count throws(RenderingError) in try Self.fit(count, stride: unsafe MemoryLayout<field_node>.stride) }
        try Self.fit(conditions.measurements.count, stride: unsafe MemoryLayout<field_measurement>.stride)
        let isWhole = conditions.measurements.allSatisfy { measurement in measurement.distribution.count == MemoryLayout<field_distribution>.size }
        try RenderingError.require(isWhole, .unfit, stating: "A distribution needs all of its bins")
        try all.encodeEach { record throws(RenderingError) in try record.fit() }
        self.init(lists: shown, fields: fields, order: found.keys, pictures: pictures)
    }

    @safe package func withNodes<Value>(_ read: (FieldNodes) -> Value) -> Value {
        let writer = RecordWriter(order: order, pictures: pictures)
        let nodes = unsafe ([fields] + lists).map { list in
            let written = unsafe list.map { entry in unsafe writer.node(entry.record, type: entry.type) }
            return unsafe (first: writer.arena.list(written).map { first in unsafe UnsafePointer(first) }, count: written.count)
        }
        return withExtendedLifetime(writer) { unsafe read(FieldNodes(fields: nodes[0], lists: Array(nodes.dropFirst()), writer: writer)) }
    }

    fileprivate static func fit(_ count: Int, stride: Int, at place: String? = nil) throws(RenderingError) {
        try RenderingError.require(stride > 0 && count >= 0 && count <= Int(UInt32.max) / stride, .unfit, at: place, stating: "\(count) items of \(stride) bytes exceed the field address range")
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
    package let kinds: UInt32
    package let pictures: [FieldPicture]
    package let reach: Double
    package let isMoving: Bool
    package let readsContent: Bool

    package func heading<Heading: BitwiseCopyable>(as _: Heading.Type) -> Heading { unsafe heading.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Heading.self) } }
}

struct FieldShare: Hashable, Sendable {
    let field: Field
    let measure: field_measure
    var extent: SIMD2<Float>
}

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
        let row = cause == .list ? Int(part) : nil
        let facts = [reason == 0 ? nil : "reason \(reason)", entry == 0 ? nil : "entry \(entry)", row.map { "row \($0)" } ?? (part == 0 ? nil : "part \(part)")].compactMap(\.self)
        let description = ([cause.meaning ?? String(describing: cause)] + facts).joined(separator: ", ")
        return cause == .memory ? .operationFailed(.out_of_memory, nil) : .refused(.init(kind, at: field?.record.name, row: row, stating: description))
    }
}

private struct PlacedList {
    let place: Int
    let count: Int
    let row: RecordLayout
}

@safe private struct RecordWriter {
    let arena: RecordArena
    let order: OrderedSet<Field>
    private let pictures: OrderedSet<FieldPicture>
    @unsafe private let tokens: OrderedSet<UnsafeMutableRawPointer>

    init(order: OrderedSet<Field>, pictures: OrderedSet<FieldPicture>) {
        let arena = RecordArena()
        (self.arena, self.order, self.pictures) = (arena, order, pictures)
        let first = unsafe arena.room(pictures.count, alignment: 1)
        unsafe tokens = OrderedSet(pictures.indices.map { index in unsafe first.advanced(by: index) })
    }

    func number(of field: Field) -> UInt32 { order.firstIndex(of: field).map { index in UInt32(index + 1) } ?? 0 }

    @unsafe func node(_ record: AuthoredRecord, type: UInt32) -> field_node {
        let controls = unsafe record.members.compactMap { member in unsafe control(member) }
        let bytes = unsafe arena.copy(record.bytes, alignment: record.layout.alignment)
        var lists: [Int: (first: UnsafeMutableRawPointer, stride: Int)] = unsafe [:]
        record.members.forEach { member in
            switch (member.content, member.slot) {
            case (.rows(let rows, let count), let slot?):
                let address = unsafe bytes.advanced(by: member.offset)
                let first = unsafe arena.copy(rows.bytes, alignment: slot.row.alignment)
                unsafe address.storeBytes(of: count == 0 ? nil : first, toByteOffset: slot.first, as: UnsafeMutableRawPointer?.self)
                unsafe address.storeBytes(of: UInt32(count), toByteOffset: slot.count, as: UInt32.self)
                unsafe address.storeBytes(of: UInt32.zero, toByteOffset: slot.offset, as: UInt32.self)
                unsafe lists[member.offset] = unsafe (first, slot.row.stride)
            default: ()
            }
        }
        record.members.forEach { member in
            let row = unsafe member.row.flatMap { row in unsafe lists[row.list].map { list in unsafe list.first.advanced(by: row.index * list.stride) } }
            let at = unsafe row ?? bytes
            switch member.content {
            case .field(let field): unsafe at.storeBytes(of: number(of: field), toByteOffset: member.offset, as: UInt32.self)
            case .picture(let picture): unsafe at.storeBytes(of: slot(of: picture), toByteOffset: member.offset, as: field_picture_slot.self)
            case .following, .rows, .refused: ()
            }
        }
        return unsafe field_node(type: type, control_count: UInt32(controls.count), record: UnsafeRawPointer(bytes), controls: arena.list(controls))
    }

    @unsafe func picture(in slot: field_picture_slot) -> FieldPicture? { unsafe slot.texture.flatMap { token in unsafe tokens.firstIndex(of: token) }.map { pictures[$0] } }

    @unsafe private func control(_ member: AuthoredRecord.Member) -> field_control? {
        switch member.content {
        case .field, .picture, .rows, .refused: return nil
        case .following(let following, let lanes, let scalar):
            return unsafe field_control(
                response: following.response.record(in: arena), field: number(of: following.field), lane: following.lane, reach: following.reach, lanes: UInt16(lanes), offset: UInt32(member.offset),
                mask: 0, scalar: scalar, rows: member.row.map { row in UInt32(row.list + 1) } ?? 0, row: member.row.map { row in UInt32(row.index) } ?? 0, least: 0, most: 0)
        }
    }

    @unsafe private func slot(of picture: FieldPicture) -> field_picture_slot {
        let token = unsafe picture.source == .content ? nil : pictures.firstIndex(of: picture).map { index in unsafe tokens[index] }
        return unsafe field_picture_slot(texture: token, path: nil, content: picture.holds, form: picture.form, slot: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

extension Field {
    package var readsContent: Bool { (try? sources().contains { $0.source == .content }) ?? false }
    var isEverMoving: Bool { (try? AuthoredRecord(UInt32.zero, [.field(self, at: \.self)]).lowered(under: FieldConditions(isSketched: true)))?.isMoving == true }
    var isMeasurable: Bool { (try? sources().allSatisfy(\.isMeasurable)) == true }

    @unsafe package func made(by build: (UnsafeRawPointer, UnsafeMutableRawPointer?) -> field_made) -> Data? {
        let lists = try? FieldLists(stating: [[(type: 0, record: record)]])
        return lists?.withNodes { nodes -> Data? in
            let written = unsafe nodes.lists[0].first.unsafelyUnwrapped.pointee.record
            let needed = unsafe build(written, nil)
            switch needed.reason {
            case 0 where needed.bytes > 0 && UInt32(exactly: needed.bytes) != nil:
                var rows = Data(count: needed.bytes)
                let answer = unsafe rows.withUnsafeMutableBytes { bytes in unsafe build(written, bytes.baseAddress) }
                return answer.reason == 0 && answer.bytes == needed.bytes ? rows : nil
            default: return nil
            }
        }
    }

    func sources(over extent: SIMD2<Float> = .zero) throws(RenderingError) -> OrderedSet<FieldPicture> {
        try OrderedSet(FieldConditions(extent: extent).dependencies(of: [self]).values.flatMap(\.pictures))
    }
}

extension FieldPicture {
    var isMeasurable: Bool {
        switch source {
        case .texture, .file, .image: true
        case .content, .made: false
        }
    }
}

// --- [VALIDATION]

extension AuthoredRecord {
    fileprivate func fit() throws(RenderingError) {
        let refused = refusals.filter { refusal in
            switch refusal.reason {
            case .outside: false
            default: true
            }
        }
        try RenderingError.require(none: refused + members.compactMap(\.refusal))
        try FieldLists.fit(bytes.count, stride: 1, at: name)
        try FieldLists.fit(members.count, stride: unsafe MemoryLayout<field_control>.stride, at: name)
        let lists = try placedLists()
        let whole = lists.values.reduce(bytes.count) { (end: Int, list: PlacedList) -> Int in RecordArena.aligned(end) + list.count * list.row.stride }
        try FieldLists.fit(whole, stride: 1, at: name)
        try members.encodeEach { member throws(RenderingError) in try fit(member, beside: lists) }
    }

    private func placedLists() throws(RenderingError) -> [Int: PlacedList] {
        let stated = try members.map { member throws(RenderingError) -> PlacedList? in
            switch (member.content, member.slot) {
            case (.rows(let rows, let count), let slot?):
                try FieldLists.fit(count, stride: slot.row.stride, at: name)
                let pointer = unsafe MemoryLayout<UnsafeRawPointer>.size
                let end = max(slot.first + pointer, slot.count + MemoryLayout<UInt32>.size, slot.offset + MemoryLayout<UInt32>.size)
                let isPlaced: Bool = member.row == nil && member.offset >= 0 && member.offset <= bytes.count - end && rows.bytes.count == slot.row.stride * count
                try RenderingError.require(isPlaced, .unfit, at: name, stating: "The list at \(member.offset) leaves its record")
                return PlacedList(place: member.offset, count: count, row: slot.row)
            case (.rows, nil): throw .refused(.init(.unfit, at: name, stating: "The list at \(member.offset) needs its own measured storage"))
            case (.field, _), (.picture, _), (.following, _), (.refused, _): return nil
            }
        }
        let lists = stated.compactMap(\.self)
        let placed: [Int: [PlacedList]] = Dictionary(grouping: lists) { list in list.place }
        try RenderingError.require(placed.count == lists.count, .repeated, at: name, stating: "\(name) declares a list twice")
        return placed.compactMapValues { lists in lists.first }
    }

    private func fit(_ member: Member, beside lists: [Int: PlacedList]) throws(RenderingError) {
        let list = member.row.flatMap { row in lists[row.list].flatMap { list in (0..<list.count).contains(row.index) ? list : nil } }
        try member.row.map { row throws(RenderingError) in
            try RenderingError.require(list != nil, .refused(.init(.absent, at: name, row: row.index, stating: "\(name) has no row \(row.index) at \(row.list)")))
        }
        let width: Int
        switch member.content {
        case .field: width = MemoryLayout<UInt32>.size
        case .picture: width = unsafe MemoryLayout<field_picture_slot>.size
        case .rows, .refused: return
        case .following(let follower, let lanes, let scalar):
            width = lanes * Int(parameter_scalar_size(scalar))
            try FieldLists.fit(follower.response.knots.count, stride: MemoryLayout<field_knot>.stride, at: name)
            try RenderingError.require((1...4).contains(lanes) && width > 0, .unfit, at: name, stating: "A control needs one to four numeric lanes")
        }
        let room = list?.row.stride ?? bytes.count
        try RenderingError.require(member.offset >= 0 && member.offset <= room - width, .unfit, at: name, stating: "The control at \(member.offset) needs \(width) bytes of \(room)")
    }
}

// --- [LOWERING]

extension AuthoredRecord {
    package func lowered(
        behind heading: Self? = nil, under conditions: FieldConditions = .init(), types: FieldTypes = .shared,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> LoweredRecord {
        let whole = heading.map { heading in heading.followed(by: self) } ?? self
        let lists = try FieldLists(stating: [[(type: 0, record: whole)]], under: conditions, types: types)
        let kinds = lists.fields.reduce(field_kind_bit(field_kind.value.rawValue)) { mask, field in mask | field_kind_bit(field.type) }
        let start = heading.map { heading in RecordArena.aligned(heading.bytes.count) } ?? 0
        let own = lists.lists[0][0].record
        switch lists.withNodes({ nodes in unsafe own.lowered(from: start, through: nodes, kinds: kinds, under: conditions, types: types) }) {
        case .success(let lowered): return lowered
        case .failure(let refusal):
            switch try conditions.eased(after: refusal, preparing: prepare) {
            case nil: throw refusal.error
            case let eased?: return try lowered(behind: heading, under: eased, types: types, preparing: prepare)
            }
        }
    }

    @unsafe private func lowered(from start: Int, through nodes: FieldNodes, kinds: UInt32, under conditions: FieldConditions, types: FieldTypes) -> Result<LoweredRecord, FieldRefusal> {
        let (writer, own) = unsafe (nodes.writer, nodes.lists[0].first.unsafelyUnwrapped.pointee)
        let (arena, record) = unsafe (writer.arena, UnsafeMutableRawPointer(mutating: own.record))
        let results = OrderedSet(
            members.compactMap { member -> Field? in
                switch member.content {
                case .field(let field): field
                case .following, .picture, .rows, .refused: nil
                }
            })
        let measurements = unsafe conditions.measurements.compactMap { measurement in
            unsafe writer.order.contains(measurement.field)
                ? field_measurement(
                    field: writer.number(of: measurement.field), measure: measurement.measure,
                    distribution: arena.value(measurement.distribution.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: field_distribution.self) })) : nil
        }
        var graph = unsafe field_graph(
            fields: nodes.fields.first, field_count: nodes.fields.count, controls: own.controls, control_count: Int(own.control_count), results: arena.list(results.map(writer.number(of:))),
            result_count: results.count, added: types.added(), added_count: types.count, measurements: arena.list(measurements), measurement_count: measurements.count, extent: conditions.extent,
            time: Float(conditions.time), shutter: Float(conditions.shutter))
        let lists = unsafe lists(in: record)
        let storageLists = unsafe arena.list(lists)

        func lower(into chain: UnsafeMutableRawPointer?, _ slots: UnsafeMutablePointer<field_picture_slot>?, sized: field_lowered? = nil) -> Result<field_lowered, FieldRefusal> {
            var storage = unsafe field_storage(
                record: record, lists: storageLists, list_count: lists.count, bytes: chain, capacity: Int(sized?.bytes ?? 0), pictures: slots, picture_capacity: Int(sized?.pictures ?? 0))
            let lowered = unsafe field_graph_lower(&graph, &storage)
            let index = Int(lowered.field) - 1
            let field = writer.order.indices.contains(index) ? writer.order[index] : nil
            return lowered.refusal == .none ? .success(lowered) : .failure(FieldRefusal(cause: lowered.refusal, field: field, reason: lowered.reason, entry: lowered.entry, part: lowered.part))
        }
        return lower(into: nil, nil).flatMap { sized -> Result<LoweredRecord, FieldRefusal> in
            let chain = unsafe arena.room(Int(sized.bytes))
            let slots = unsafe arena.rows(Int(sized.pictures), of: field_picture_slot.self)
            return unsafe lower(into: chain, slots, sized: sized).flatMap { lowered -> Result<LoweredRecord, FieldRefusal> in
                switch (lowered.bytes, lowered.pictures) {
                case (let bytes, let pictures) where bytes > sized.bytes || pictures > sized.pictures: return .failure(FieldRefusal(cause: .capacity))
                default: break
                }
                let numbered = unsafe UnsafeBufferPointer(start: slots, count: Int(lowered.pictures)).compactMap { slot in unsafe writer.picture(in: slot) }
                switch numbered.count {
                case Int(lowered.pictures): break
                default: return .failure(FieldRefusal(cause: .picture))
                }
                let bound = OrderedSet(numbered).union(pictures.filter { picture in picture.source != .content })
                let laid = unsafe packed(record, lists: lists, from: start, answering: results, pictures: bound)
                return unsafe .success(
                    LoweredRecord(
                        heading: laid.prefix(start), bytes: Data(laid.dropFirst(start)), chain: Data(bytes: chain, count: Int(lowered.bytes)), kinds: lowered.bytes == 0 ? 0 : kinds,
                        pictures: bound.elements, reach: Double(lowered.reach), isMoving: lowered.moving != 0 || bound.contains(where: \.isMoving),
                        readsContent: lowered.content != 0 || pictures.contains { picture in picture.source == .content }))
            }
        }
    }

    @unsafe private func lists(in record: UnsafeMutableRawPointer) -> [field_list] {
        unsafe members.compactMap { member in
            switch (member.content, member.slot) {
            case (.rows(let rows, let count), let slot?) where count > 0:
                let first = unsafe record.loadUnaligned(fromByteOffset: member.offset + slot.first, as: UnsafeMutableRawPointer.self)
                return unsafe field_list(rows: first, place: UInt32(member.offset + 1), count: UInt32(count), size: UInt32(rows.bytes.count / count), reserved: 0)
            default: return nil
            }
        }
    }

    @unsafe private func packed(_ record: UnsafeMutableRawPointer, lists: [field_list], from start: Int, answering results: OrderedSet<Field>, pictures: OrderedSet<FieldPicture>) -> Data {
        func number<Entry: Hashable>(_ entry: Entry, in entries: OrderedSet<Entry>) -> UInt32 { entries.firstIndex(of: entry).map { index in UInt32(index + 1) } ?? 0 }
        var data = unsafe Data(bytes: record, count: bytes.count)
        var positions: [Int: (base: Int, stride: Int)] = [:]
        let first = unsafe Dictionary(uniqueKeysWithValues: lists.map { list in unsafe (Int(list.place) - 1, list.rows) })
        members.forEach { member in
            switch (member.content, member.slot) {
            case (.rows(let rows, let count), let slot?):
                let base = RecordArena.aligned(data.count)
                data.append(Data(count: base - data.count))
                data.store(UInt.zero, at: member.offset + slot.first)
                data.store(UInt32(count), at: member.offset + slot.count)
                data.store(UInt32(base - (member.offset < start ? 0 : start)), at: member.offset + slot.offset)
                positions[member.offset] = (base, rows.bytes.count / max(1, count))
                unsafe first[member.offset].map { first in unsafe data.append(Data(bytes: first, count: rows.bytes.count)) }
            default: return
            }
        }
        members.forEach { member in
            let base = member.row.flatMap { row in positions[row.list].map { $0.base + $0.stride * row.index } } ?? 0
            let offset = base + member.offset
            switch member.content {
            case .field(let field): data.store(number(field, in: results), at: offset)
            case .picture(let picture): unsafe data.store(field_picture_slot(texture: nil, path: nil, content: picture.holds, form: picture.form, slot: number(picture, in: pictures)), at: offset)
            case .following, .rows, .refused: return
            }
        }
        return data
    }

    fileprivate func timed(by clock: Field) -> Self {
        unsafe timed(by: clock, at: \field_noise.clock).timed(by: clock, at: \field_scatter.clock).timed(by: clock, at: \field_time.clock).timed(by: clock, at: \field_touches.clock)
    }

    private func timed<Record: BitwiseCopyable>(by clock: Field, at place: KeyPath<Record, UInt32>) -> Self {
        let isTimed = name == String(describing: Record.self) && !members.contains { member in member.offset == MemoryLayout<Record>.place(of: place) }
        return isTimed ? adding(FieldMember.field(clock, at: place)) : self
    }
}
