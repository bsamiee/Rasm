internal import CasePathsCore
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

    fileprivate static let kinds: [String: (number: UInt32, bases: [Int], clock: Int?)] = Dictionary(
        uniqueKeysWithValues: (1..<field_kind.added.rawValue).compactMap(field_kind.init(rawValue:)).compactMap { kind in
            unsafe field_kind_type(kind).map { address in
                let type = unsafe address.pointee
                let members = unsafe UnsafeBufferPointer(start: type.members, count: type.member_count)
                let bases = unsafe members.compactMap { member in member.kind == .basis ? Int(member.offset) : nil }
                let clock: Int? =
                    switch kind {
                    case .noise: MemoryLayout<field_noise>.offset(of: \.clock)
                    case .scatter: MemoryLayout<field_scatter>.offset(of: \.clock)
                    case .time: MemoryLayout<field_time>.offset(of: \.clock)
                    case .touches: unsafe MemoryLayout<field_touches>.offset(of: \.clock)
                    default: nil
                    }
                return unsafe (String(cString: type.name), (kind.rawValue, bases, clock))
            }
        })

    @unsafe fileprivate let added: @Sendable () -> UnsafePointer<field_type>?
    fileprivate let count: Int
    private let names: [String: UInt32]

    @unsafe package init(count: Int, added: @escaping @Sendable () -> UnsafePointer<field_type>?) {
        unsafe self.added = added
        self.count = count
        let entries = unsafe UnsafeBufferPointer(start: added(), count: count).enumerated().map { index, type in unsafe (String(cString: type.name), field_kind.added.rawValue + UInt32(index)) }
        names = Dictionary(entries) { first, _ in first }
    }

    package static func basisOffsets(of record: AuthoredRecord) -> [Int]? { kinds[record.name]?.bases }

    fileprivate func type(of record: AuthoredRecord) throws(RenderingError) -> UInt32 {
        try RenderingError.require(Self.kinds[record.name]?.number ?? names[record.name], or: FieldRefusal(cause: .type, field: Field(record)).error)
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

    func dependencies(of roots: [Field]) throws(RenderingError) -> OrderedDictionary<Field, AuthoredRecord> {
        let clock = delay == 0 ? nil : Field(field_time(clock: 0, offset: Float(delay), pace: 1, hold: 0, period: 0, returning: 0))
        var order: OrderedDictionary<Field, AuthoredRecord> = [:]
        var active: Set<Field> = []
        var visits = roots.reversed().map { (field: $0, record: Optional<AuthoredRecord>.none) }
        while let (field, resolved) = visits.popLast() {
            switch resolved {
            case let record?:
                active.remove(field)
                order[field] = record
            case nil where order[field] == nil:
                let source = shown((prepared[field] ?? field).record(over: extent))
                let record = clock.map { clock in field == clock ? source : source.timed(by: clock) } ?? source
                try RenderingError.require(active.insert(field).inserted, .circular, at: record.name, stating: "\(record.name) refers to itself")
                visits.append((field, record))
                visits.append(contentsOf: record.reads.reversed().map { ($0, nil) })
            case nil: continue
            }
        }
        return order
    }

    fileprivate func shown(_ record: AuthoredRecord) -> AuthoredRecord { content.map(record.showing) ?? record }

    fileprivate func eased(after refusal: FieldRefusal, preparing prepare: (Field) throws(RenderingError) -> Field?) throws(RenderingError) -> Self? {
        switch (refusal.cause, refusal.field) {
        case (.steps, let field?), (.places, let field?): return try prepared[field] == nil ? prepare(field).map { picture in with { eased in eased.prepared[field] = picture } } : nil
        case (.distribution, let field?) where !measurements.contains(where: { held in held.field == field && held.measure.rawValue == refusal.reason }):
            return try field_measure(rawValue: refusal.reason).flatMap { measure throws(RenderingError) in
                let share = FieldShare(field: field, measure: measure, extent: extent)
                return try (isSketched ? share.blank : share.measurement()).map { measurement in with { eased in eased.measurements.append(measurement) } }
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
        let records = shown.joined().map(\.record)
        let found = try conditions.dependencies(of: records.flatMap(\.reads))
        let fields = try found.values.map { record throws(RenderingError) in (type: try types.type(of: record), record: record) }
        let pictures = OrderedSet(found.values.lazy.flatMap(\.pictures)).union(records.lazy.flatMap(\.pictures))
        try Self.fit(pictures.count, stride: unsafe MemoryLayout<field_picture_slot>.stride)
        try ([fields.count] + shown.map(\.count)).forEach { count throws(RenderingError) in try Self.fit(count, stride: unsafe MemoryLayout<field_node>.stride) }
        try Self.fit(conditions.measurements.count, stride: unsafe MemoryLayout<field_measurement>.stride)
        let isWhole = conditions.measurements.allSatisfy { measurement in measurement.distribution.count == MemoryLayout<field_distribution>.size }
        try RenderingError.require(isWhole, .unfit, stating: "A distribution needs all of its bins")
        try found.values.forEach { record throws(RenderingError) in try record.fit() }
        try records.forEach { record throws(RenderingError) in try record.fit() }
        self.init(lists: shown, fields: fields, order: found.keys, pictures: pictures.filter { $0.source != .content })
    }

    fileprivate var writer: RecordWriter { RecordWriter(order: order, pictures: pictures) }

    @safe package func withNodes<Value>(_ read: (FieldNodes) -> Value) -> Value {
        let writer = self.writer
        defer { extendLifetime(writer) }
        return unsafe read(FieldNodes(fields: writer.nodes(fields), lists: lists.map { list in unsafe writer.nodes(list) }, writer: writer))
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
        func detail(_ name: String, _ value: UInt32) -> String? { value == 0 ? nil : "\(name) \(value)" }

        func refused(_ kind: RenderingError.Refusal.Reason, row: Int? = nil) -> RenderingError {
            let place = row.map { "row \($0)" } ?? detail("part", part)
            let facts: [String?] = [cause.meaning ?? String(describing: cause), detail("reason", reason), detail("entry", entry), place]
            let description = facts.compactMap(\.self).joined(separator: ", ")
            return .refused(.init(kind, at: field?.record.name, row: row, stating: description))
        }
        return switch cause {
        case .type: refused(.unknown)
        case .order: refused(.circular)
        case .record: refused(.invalid)
        case .list: refused(.unfit, row: Int(part))
        case .steps, .places, .visits, .capacity: refused(.unfit)
        case .none, .distribution, .picture: refused(.missing)
        case .memory: .operationFailed(.out_of_memory, nil)
        }
    }
}

@safe private struct RecordWriter {
    let arena: RecordArena
    let order: OrderedSet<Field>
    private let pictures: OrderedSet<FieldPicture>
    @unsafe private let first: UnsafeMutableRawPointer?

    init(order: OrderedSet<Field>, pictures: OrderedSet<FieldPicture>) {
        let arena = RecordArena()
        (self.arena, self.order, self.pictures) = (arena, order, pictures)
        unsafe first = pictures.isEmpty ? nil : arena.room(pictures.count)
    }

    @unsafe func nodes(_ entries: [(type: UInt32, record: AuthoredRecord)]) -> (first: UnsafePointer<field_node>?, count: Int) {
        let nodes = unsafe entries.lazy.map { type, record in unsafe node(record, type: type).value }
        return unsafe (arena.buffer(nodes), entries.count)
    }

    @unsafe func node(_ record: AuthoredRecord, type: UInt32) -> (value: field_node, lists: OrderedDictionary<Int, field_list>) {
        let controls = unsafe record.members.compactMap { member in unsafe control(member) }
        let bytes = unsafe arena.copy(record.bytes, alignment: record.layout.alignment)
        var lists: OrderedDictionary<Int, field_list> = unsafe [:]
        record.members.forEach { member in
            switch member.content {
            case .rows(let rows, let count, let slot):
                let address = unsafe bytes.advanced(by: member.offset)
                let first = unsafe count == 0 ? nil : arena.copy(rows.bytes, alignment: slot.row.alignment)
                unsafe address.storeBytes(of: first, toByteOffset: slot.first, as: UnsafeMutableRawPointer?.self)
                unsafe address.storeBytes(of: UInt32(count), toByteOffset: slot.count, as: UInt32.self)
                unsafe address.storeBytes(of: UInt32.zero, toByteOffset: slot.offset, as: UInt32.self)
                unsafe lists[member.offset] = unsafe first.map { first in
                    unsafe field_list(rows: first, place: UInt32(member.offset + 1), count: UInt32(count), size: UInt32(slot.row.stride), reserved: 0)
                }
            default: ()
            }
        }
        record.members.forEach { member in
            let row = unsafe member.row.flatMap { row in unsafe lists[row.list].map { list in unsafe list.rows.advanced(by: row.index * Int(list.size)) } }
            let at = unsafe row ?? bytes
            switch member.content {
            case .field(let field): unsafe at.storeBytes(of: order.number(of: field), toByteOffset: member.offset, as: UInt32.self)
            case .picture(let picture): unsafe at.storeBytes(of: slot(of: picture), toByteOffset: member.offset, as: field_picture_slot.self)
            case .following, .rows, .refused: ()
            }
        }
        return unsafe (field_node(type: type, control_count: UInt32(controls.count), record: UnsafeRawPointer(bytes), controls: arena.buffer(controls)), lists)
    }

    @unsafe func picture(in slot: field_picture_slot) -> FieldPicture? {
        unsafe slot.texture.flatMap { token in
            let index = unsafe UInt(bitPattern: token) &- UInt(bitPattern: first)
            return index < UInt(pictures.count) ? pictures[Int(index)] : nil
        }
    }

    @unsafe private func control(_ member: AuthoredRecord.Member) -> field_control? {
        unsafe member.content.following.map { following, lanes, scalar in
            let (rows, row) = member.row.map { row in (UInt32(row.list + 1), UInt32(row.index)) } ?? (0, 0)
            return unsafe field_control(
                response: following.response.record(in: arena), field: order.number(of: following.field), lane: following.lane, reach: following.reach, lanes: UInt16(lanes),
                offset: UInt32(member.offset), mask: 0, scalar: scalar, rows: rows, row: row, least: 0, most: 0)
        }
    }

    @unsafe private func slot(of picture: FieldPicture) -> field_picture_slot {
        let token = unsafe pictures.firstIndex(of: picture).flatMap { index in unsafe first?.advanced(by: index) }
        return unsafe field_picture_slot(texture: token, path: nil, content: picture.holds, form: picture.form, slot: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OrderedSet { fileprivate func number(of entry: Element) -> UInt32 { firstIndex(of: entry).map { index in UInt32(index + 1) } ?? 0 } }

// --- [FIELDS]

extension Field {
    package var readsContent: Bool { (try? sources().contains { $0.source == .content }) ?? false }
    var isEverMoving: Bool { (try? AuthoredRecord(UInt32.zero, [.field(self, at: \.self)]).lowered(under: FieldConditions(isSketched: true)))?.isMoving == true }

    @unsafe package func made(by build: (UnsafeRawPointer, UnsafeMutableRawPointer?) -> field_made) -> Data? {
        let lists = try? FieldLists(stating: [[(type: 0, record: record)]])
        return lists.flatMap { lists -> Data? in
            let writer = lists.writer
            defer { extendLifetime(writer) }
            let written = unsafe writer.node(lists.lists[0][0].record, type: 0).value.record
            let needed = unsafe build(written, nil)
            switch needed.reason {
            case 0 where needed.bytes > 0 && UInt32(exactly: needed.bytes) != nil:
                var rows = Data(count: needed.bytes)
                let answer = unsafe rows.withUnsafeMutableBytes { bytes in unsafe build(written, bytes.baseAddress) }
                return answer.reason == 0 && answer.bytes == needed.bytes && answer.count == needed.count ? rows : nil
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
        let refused = refusals.lazy.filter { refusal in
            switch refusal.reason {
            case .outside: false
            default: true
            }
        }
        try RenderingError.require(none: refused)
        try FieldLists.fit(bytes.count, stride: 1, at: name)
        try FieldLists.fit(members.count, stride: unsafe MemoryLayout<field_control>.stride, at: name)
        let lists = try placedLists()
        try members.forEach { member throws(RenderingError) in try fit(member, beside: lists) }
    }

    private func placedLists() throws(RenderingError) -> [Int: (count: Int, stride: Int)] {
        let lists = members.compactMap { member in member.content.rows.map { (member, $0) } }
        _ = try lists.folded(from: bytes.count) { end, list throws(RenderingError) in
            let (member, (rows, count, slot)) = list
            try FieldLists.fit(count, stride: slot.row.stride, at: name)
            let width = unsafe max(slot.first + MemoryLayout<UnsafeRawPointer>.size, slot.count + MemoryLayout<UInt32>.size, slot.offset + MemoryLayout<UInt32>.size)
            let placed = member.row == nil && member.offset >= 0 && member.offset <= bytes.count - width && rows.bytes.count == slot.row.stride * count
            try RenderingError.require(placed, .unfit, at: name, stating: "The list at \(member.offset) leaves its record")
            let next = RecordArena.aligned(end) + rows.bytes.count
            try FieldLists.fit(next, stride: 1, at: name)
            return next
        }
        let placed = Dictionary(lists.lazy.map { member, list in (member.offset, (count: list.count, stride: list.slot.row.stride)) }) { first, _ in first }
        try RenderingError.require(placed.count == lists.count, .repeated, at: name, stating: "\(name) declares a list twice")
        return placed
    }

    private func fit(_ member: Member, beside lists: [Int: (count: Int, stride: Int)]) throws(RenderingError) {
        let room =
            try member.row.map { row throws(RenderingError) -> Int in
                switch lists[row.list] {
                case let list? where (0..<list.count).contains(row.index): list.stride
                default: throw .refused(.init(.absent, at: name, row: row.index, stating: "\(name) has no row \(row.index) at \(row.list)"))
                }
            } ?? bytes.count
        let width: Int
        switch member.content {
        case .field: width = MemoryLayout<UInt32>.size
        case .picture: width = unsafe MemoryLayout<field_picture_slot>.size
        case .rows, .refused: return
        case .following(let follower, let lanes, let scalar):
            try FieldLists.fit(follower.response.knots.count, stride: MemoryLayout<field_knot>.stride, at: name)
            try RenderingError.require((1...SIMD4<Float>.scalarCount).contains(lanes) && scalar.size > 0, .unfit, at: name, stating: "A control needs one to four numeric lanes")
            width = lanes * Int(scalar.size)
        }
        try RenderingError.require(member.offset >= 0 && member.offset <= room - width, .unfit, at: name, stating: "The control at \(member.offset) needs \(width) bytes of \(room)")
    }
}

// --- [LOWERING]

extension AuthoredRecord {
    package func lowered(
        behind heading: Self? = nil, under conditions: FieldConditions = .init(), types: FieldTypes = .shared,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> LoweredRecord {
        let (whole, start) = heading.map { heading in (heading.followed(by: self), RecordArena.aligned(heading.bytes.count)) } ?? (self, 0)
        func attempt(_ current: FieldConditions) throws(RenderingError) -> Result<LoweredRecord, FieldRefusal> {
            let lists = try FieldLists(stating: [[(type: 0, record: whole)]], under: current, types: types)
            return Result { () throws(FieldRefusal) in try lists.lists[0][0].record.lowered(from: start, through: lists, under: current, types: types) }
        }
        var current = conditions
        var result = try attempt(current)
        while case .failure(let refusal) = result, let eased = try current.eased(after: refusal, preparing: prepare) {
            current = eased
            result = try attempt(eased)
        }
        return try result.mapError(\.error).get()
    }

    private func lowered(from start: Int, through graphLists: FieldLists, under conditions: FieldConditions, types: FieldTypes) throws(FieldRefusal) -> LoweredRecord {
        let writer = graphLists.writer
        defer { extendLifetime(writer) }
        let fields = unsafe writer.nodes(graphLists.fields)
        let (own, lists) = unsafe writer.node(self, type: 0)
        let (arena, record) = unsafe (writer.arena, UnsafeMutableRawPointer(mutating: own.record))
        let results = OrderedSet(members.lazy.compactMap { $0.content.field })
        let measurements = unsafe conditions.measurements.compactMap { measurement in
            unsafe writer.order.firstIndex(of: measurement.field).map { index in
                unsafe field_measurement(
                    field: UInt32(index + 1), measure: measurement.measure,
                    distribution: arena.copy(measurement.distribution, alignment: MemoryLayout<field_distribution>.alignment).bindMemory(to: field_distribution.self, capacity: 1))
            }
        }
        var graph = unsafe field_graph(
            fields: fields.first, field_count: fields.count, controls: own.controls, control_count: Int(own.control_count), results: arena.buffer(results.lazy.map(writer.order.number(of:))),
            result_count: results.count, added: types.added(), added_count: types.count, measurements: arena.buffer(measurements), measurement_count: measurements.count, extent: conditions.extent,
            time: Float(conditions.time), shutter: Float(conditions.shutter))
        let storageLists = unsafe arena.buffer(lists.values)

        func lower(into chain: UnsafeMutableRawPointer? = nil, slots: UnsafeMutablePointer<field_picture_slot>? = nil, sized: field_lowered = .init()) throws(FieldRefusal) -> field_lowered {
            var storage = unsafe field_storage(
                record: record, lists: storageLists, list_count: lists.count, bytes: chain, capacity: Int(sized.bytes), pictures: slots, picture_capacity: Int(sized.pictures))
            let lowered = unsafe field_graph_lower(&graph, &storage)
            let index = Int(lowered.field) - 1
            try FieldRefusal.require(
                lowered.refusal == .none,
                .init(cause: lowered.refusal, field: writer.order.indices.contains(index) ? writer.order[index] : nil, reason: lowered.reason, entry: lowered.entry, part: lowered.part))
            return lowered
        }
        let sized = try lower()
        var chain = Data(count: Int(sized.bytes))
        let slots = unsafe sized.pictures == 0 ? nil : arena.rows(Int(sized.pictures), of: field_picture_slot.self)
        let lowered = try unsafe chain.isEmpty ? sized : chain.withUnsafeMutableBytes { bytes throws(FieldRefusal) in try unsafe lower(into: bytes.baseAddress, slots: slots, sized: sized) }
        try FieldRefusal.require(lowered.bytes <= sized.bytes && lowered.pictures <= sized.pictures, .init(cause: .capacity))
        let numbered = try unsafe UnsafeBufferPointer(start: slots, count: Int(lowered.pictures)).map { slot throws(FieldRefusal) in
            try unsafe FieldRefusal.require(writer.picture(in: slot), or: .init(cause: .picture))
        }
        let bound = OrderedSet(numbered).union(pictures.lazy.filter { picture in picture.source != .content })
        let laid = unsafe packed(record, lists: lists, from: start, answering: results, pictures: bound)
        let kinds = lowered.bytes == 0 ? 0 : graphLists.fields.reduce(field_kind_bit(field_kind.value.rawValue)) { mask, field in mask | field_kind_bit(field.type) }
        return LoweredRecord(
            heading: laid.prefix(start), bytes: Data(laid.dropFirst(start)), chain: chain.prefix(Int(lowered.bytes)), kinds: kinds, pictures: bound.elements, reach: Double(lowered.reach),
            isMoving: lowered.moving != 0 || bound.contains(where: \.isMoving), readsContent: lowered.content != 0 || pictures.contains { picture in picture.source == .content })
    }

    @unsafe private func packed(
        _ record: UnsafeMutableRawPointer, lists: OrderedDictionary<Int, field_list>, from start: Int, answering results: OrderedSet<Field>, pictures: OrderedSet<FieldPicture>
    ) -> Data {
        var data = unsafe Data(bytes: record, count: bytes.count)
        var positions: [Int: (base: Int, stride: Int)] = [:]
        members.forEach { member in
            switch member.content {
            case .rows(let rows, _, let slot):
                let base = RecordArena.aligned(data.count)
                data.count = base
                data.store(UInt.zero, at: member.offset + slot.first)
                data.store(UInt32(base - (member.offset < start ? 0 : start)), at: member.offset + slot.offset)
                positions[member.offset] = (base, slot.row.stride)
                unsafe lists[member.offset].map { list in unsafe data.append(contentsOf: UnsafeRawBufferPointer(start: list.rows, count: rows.bytes.count)) }
            default: return
            }
        }
        members.forEach { member in
            let base = member.row.flatMap { row in positions[row.list].map { $0.base + $0.stride * row.index } } ?? 0
            let offset = base + member.offset
            switch member.content {
            case .field(let field): data.store(results.number(of: field), at: offset)
            case .picture(let picture): unsafe data.store(field_picture_slot(texture: nil, path: nil, content: picture.holds, form: picture.form, slot: pictures.number(of: picture)), at: offset)
            case .following, .rows, .refused: return
            }
        }
        return data
    }

    fileprivate func timed(by clock: Field) -> Self {
        switch FieldTypes.kinds[name]?.clock {
        case let offset? where !members.contains(where: { member in member.row == nil && member.offset == offset }): adding(.init(offset: offset, .field(clock)))
        default: self
        }
    }
}
