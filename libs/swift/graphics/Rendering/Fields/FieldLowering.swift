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
    fileprivate struct Layout: Sendable {
        let number: UInt32
        let size: Int
        let bases: [Int]
        let inputs: [Int]
        let clock: Int?

        @unsafe init(_ type: field_type, number: UInt32) {
            self.number = number
            size = unsafe Int(type.size)
            let members = unsafe UnsafeBufferPointer(start: type.members, count: type.member_count)
            bases = unsafe members.compactMap { member in member.kind == .basis ? Int(member.offset) : nil }
            inputs = unsafe members.compactMap { member in member.kind == .field ? Int(member.offset) : nil }
            clock =
                switch field_kind(rawValue: number) {
                case .noise: MemoryLayout<field_noise>.offset(of: \.clock)
                case .scatter: MemoryLayout<field_scatter>.offset(of: \.clock)
                case .time: MemoryLayout<field_time>.offset(of: \.clock)
                case .touches: unsafe MemoryLayout<field_touches>.offset(of: \.clock)
                default: nil
                }
        }

        func number(for record: AuthoredRecord) throws(RenderingError) -> UInt32 {
            try RenderingError.require(record.bytes.count >= size, .unfit, at: record.name, stating: "\(record.name) needs \(size) bytes")
            try inputs.forEach { offset throws(RenderingError) in
                var place: String { RecordLayout.joined(record.name, record.layout.name(at: offset) ?? "") }
                try RenderingError.require(offset <= size - MemoryLayout<UInt32>.size, .unfit, at: record.name, stating: "The input at \(offset) leaves \(record.name)")
                let supplied = record.members.contains { member in member.row == nil && member.offset == offset && member.content.field != nil }
                let required = number >= field_kind.added.rawValue || number == field_kind.combination.rawValue && offset == MemoryLayout<field_combination>.offset(of: \.first)
                var blank: Bool { record.bytes.bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) == 0 }
                try RenderingError.require(supplied || !required && blank, .refused(.init(.missing, at: place, stating: "\(place) needs a field")))
            }
            return number
        }
    }

    package static let shared = unsafe Self(count: 0) { nil }

    fileprivate static let kinds: [String: Layout] = Dictionary(
        uniqueKeysWithValues: (1..<field_kind.added.rawValue).compactMap(field_kind.init(rawValue:)).compactMap { kind in
            unsafe field_kind_type(kind).map { address in unsafe (String(cString: address.pointee.name), Layout(address.pointee, number: kind.rawValue)) }
        })

    @unsafe fileprivate let added: @Sendable () -> UnsafePointer<field_type>?
    fileprivate let count: Int
    private let names: [String: Layout]

    @unsafe package init(count: Int, added: @escaping @Sendable () -> UnsafePointer<field_type>?) {
        unsafe self.added = added
        self.count = count
        let entries = unsafe UnsafeBufferPointer(start: added(), count: count).enumerated().map { index, type in
            unsafe (String(cString: type.name), Layout(type, number: field_kind.added.rawValue + UInt32(index)))
        }
        names = Dictionary(entries) { first, _ in first }
    }

    package static func basisOffsets(of record: AuthoredRecord) -> [Int]? { kinds[record.name]?.bases }

    fileprivate func type(of record: AuthoredRecord) throws(RenderingError) -> UInt32 {
        try RenderingError.require(Self.kinds[record.name] ?? names[record.name], or: FieldRefusal(cause: .type, field: Field(record)).error).number(for: record)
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

    func dependencies(of roots: some Sequence<Field>) throws(RenderingError) -> OrderedDictionary<Field, AuthoredRecord> {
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
                visits.append(contentsOf: record.members.reversed().lazy.compactMap(\.read).map { ($0, nil) })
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
    fileprivate struct Entry: Sendable {
        let type: UInt32
        let record: AuthoredRecord
        let size: Int
        let alignment: Int
        let positions: [(offset: Int, number: UInt32)]
    }

    fileprivate let lists: [[Entry]]
    fileprivate let fields: [Entry]
    fileprivate let order: OrderedSet<Field>
    fileprivate let pictures: OrderedSet<FieldPicture>
}

extension FieldLists {
    package init(stating lists: [[(type: UInt32, record: AuthoredRecord)]], under conditions: FieldConditions = .init(), types: FieldTypes = .shared) throws(RenderingError) {
        let shown = lists.map { list in list.map { (type: $0.type, record: conditions.shown($0.record)) } }
        let members = shown.joined().lazy.flatMap { $0.record.members }
        let found = try conditions.dependencies(of: members.compactMap(\.read))
        let order = found.keys
        let sources = found.values.lazy.flatMap(\.members).compactMap(\.picture)
        let pictures = OrderedSet(sources).union(members.compactMap(\.picture)).filter { $0.source != .content }
        try Self.fit(pictures.count, stride: unsafe MemoryLayout<field_picture_slot>.stride)
        try Self.fit(found.count, stride: unsafe MemoryLayout<field_node>.stride)
        let fields = try found.values.map { record throws(RenderingError) in try record.numbered(as: types.type(of: record), by: order, pictures: pictures) }
        let entries = try shown.map { list throws(RenderingError) in
            try Self.fit(list.count, stride: unsafe MemoryLayout<field_node>.stride)
            return try list.map { type, record throws(RenderingError) in try record.numbered(as: type, by: order, pictures: pictures) }
        }
        try Self.fit(conditions.measurements.count, stride: unsafe MemoryLayout<field_measurement>.stride)
        let isWhole = conditions.measurements.allSatisfy { measurement in measurement.distribution.count == MemoryLayout<field_distribution>.size }
        try RenderingError.require(isWhole, .unfit, stating: "A distribution needs all of its bins")
        self.init(lists: entries, fields: fields, order: order, pictures: pictures)
    }

    @safe package func withNodes<Value>(_ read: (FieldNodes) -> Value) -> Value {
        RecordArena.with { arena in
            let writer = RecordWriter(in: arena, pictures: pictures)
            return unsafe read(FieldNodes(fields: writer.nodes(fields), lists: lists.map { list in unsafe writer.nodes(list) }, writer: writer))
        }
    }

    fileprivate static func fit(_ count: Int, stride: Int, at place: String? = nil) throws(RenderingError) {
        try RenderingError.require(
            stride > 0 && stride <= Int(UInt32.max) && count >= 0 && count <= Int(UInt32.max) / stride, .unfit, at: place, stating: "\(count) items of \(stride) bytes exceed the field address range")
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
    private let pictures: OrderedSet<FieldPicture>
    @unsafe private let first: UnsafeMutableRawPointer?

    init(in arena: RecordArena, pictures: OrderedSet<FieldPicture>) {
        (self.arena, self.pictures) = (arena, pictures)
        unsafe first = pictures.isEmpty ? nil : arena.room(pictures.count)
    }

    @unsafe func nodes(_ entries: [FieldLists.Entry]) -> (first: UnsafePointer<field_node>?, count: Int) {
        let nodes = unsafe entries.lazy.map { entry in unsafe node(entry).value }
        return unsafe (arena.buffer(nodes), entries.count)
    }

    @unsafe func node(_ entry: FieldLists.Entry) -> (value: field_node, lists: [field_list]) {
        let record = entry.record
        let bytes = unsafe arena.room(entry.size, alignment: entry.alignment)
        unsafe record.bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: record.bytes.count))
        var end = record.bytes.count
        var lists: [field_list] = unsafe []
        let members = zip(record.members, entry.positions)
        members.forEach { member, position in
            switch member.content {
            case .rows(let rows, _, let slot):
                _ = unsafe bytes.advanced(by: end).initializeMemory(as: UInt8.self, repeating: 0, count: position.offset - end)
                let first = unsafe bytes.advanced(by: position.offset)
                unsafe rows.bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: first, count: rows.bytes.count))
                end = position.offset + rows.bytes.count
                let address = unsafe bytes.advanced(by: member.offset)
                unsafe address.storeBytes(of: position.number == 0 ? nil : first, toByteOffset: slot.first, as: UnsafeMutableRawPointer?.self)
                unsafe address.storeBytes(of: position.number, toByteOffset: slot.count, as: UInt32.self)
                unsafe address.storeBytes(of: UInt32.zero, toByteOffset: slot.offset, as: UInt32.self)
                unsafe lists.append(field_list(rows: first, place: UInt32(member.offset + 1), count: position.number, size: UInt32(slot.row.stride), reserved: 0))
            default: break
            }
        }
        var controls: [field_control] = unsafe []
        members.forEach { member, position in
            let (offset, number) = position
            switch member.content {
            case .field: unsafe bytes.storeBytes(of: number, toByteOffset: offset, as: UInt32.self)
            case .picture(let picture):
                let token = unsafe number == 0 ? nil : first?.advanced(by: Int(number) - 1)
                let slot = unsafe field_picture_slot(texture: token, path: nil, content: picture.holds, form: picture.form, slot: 0)
                unsafe bytes.storeBytes(of: slot, toByteOffset: offset, as: field_picture_slot.self)
            case .following(let following, let lanes, let scalar):
                let (rows, row) = member.row.map { row in (UInt32(row.list + 1), UInt32(row.index)) } ?? (0, 0)
                unsafe controls.append(
                    field_control(
                        response: following.response.record(in: arena), field: number, lane: following.lane, reach: following.reach, lanes: UInt16(lanes), offset: UInt32(member.offset), mask: 0,
                        scalar: scalar, rows: rows, row: row, least: 0, most: 0))
            case .rows, .refused: break
            }
        }
        return unsafe (field_node(type: entry.type, control_count: UInt32(controls.count), record: UnsafeRawPointer(bytes), controls: arena.buffer(controls)), lists)
    }

    @unsafe func picture(in slot: field_picture_slot) -> FieldPicture? {
        unsafe slot.texture.flatMap { token in
            let index = unsafe UInt(bitPattern: token) &- UInt(bitPattern: first)
            return index < UInt(pictures.count) ? pictures[Int(index)] : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OrderedSet { fileprivate func number(of entry: Element) -> UInt32? { firstIndex(of: entry).flatMap { index in UInt32(exactly: index + 1) } } }

// --- [FIELDS]

extension Field {
    package var readsContent: Bool { (try? sources().contains { $0.source == .content }) ?? false }
    var isEverMoving: Bool { (try? AuthoredRecord(UInt32.zero, [.field(self, at: \.self)]).lowered(under: FieldConditions(isSketched: true)))?.isMoving == true }

    @unsafe package func made(by build: (UnsafeRawPointer, UnsafeMutableRawPointer?) -> field_made) -> Data? {
        let lists = try? FieldLists(stating: [[(type: 0, record: record)]])
        return lists.flatMap { lists in
            RecordArena.with { arena -> Data? in
                let writer = RecordWriter(in: arena, pictures: lists.pictures)
                let written = unsafe writer.node(lists.lists[0][0]).value.record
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
    }

    func sources(over extent: SIMD2<Float> = .zero) throws(RenderingError) -> OrderedSet<FieldPicture> {
        try OrderedSet(FieldConditions(extent: extent).dependencies(of: [self]).values.lazy.flatMap(\.members).compactMap(\.picture))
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
    fileprivate func numbered(as type: UInt32, by fields: OrderedSet<Field>, pictures: OrderedSet<FieldPicture>) throws(RenderingError) -> FieldLists.Entry {
        try refusal.map(RenderingError.refused)?.raise()
        try FieldLists.fit(bytes.count, stride: 1, at: name)
        try FieldLists.fit(members.count, stride: unsafe MemoryLayout<field_control>.stride, at: name)
        var size = bytes.count
        var alignment = max(RecordArena.alignment, layout.alignment)
        var lists: [Int: (base: Int, count: Int, stride: Int)] = [:]
        try members.forEach { member throws(RenderingError) in
            switch member.content {
            case .rows(let rows, let count, let slot):
                let stride = slot.row.stride
                try FieldLists.fit(count, stride: stride, at: name)
                let width = unsafe max(slot.first + MemoryLayout<UnsafeRawPointer>.size, slot.count + MemoryLayout<UInt32>.size, slot.offset + MemoryLayout<UInt32>.size)
                let placed = member.row == nil && member.offset >= 0 && member.offset <= bytes.count - width && rows.bytes.count == stride * count
                try RenderingError.require(placed, .unfit, at: name, stating: "The list at \(member.offset) leaves its record")
                try RenderingError.require(lists[member.offset] == nil, .repeated, at: name, stating: "\(name) declares a list twice")
                let boundary = max(RecordArena.alignment, slot.row.alignment)
                let base = RecordArena.aligned(size, alignment: boundary)
                size = base + rows.bytes.count
                try FieldLists.fit(size, stride: 1, at: name)
                alignment = max(alignment, boundary)
                lists[member.offset] = (base, count, stride)
            default: break
            }
        }
        let positions = try members.map { member throws(RenderingError) -> (offset: Int, number: UInt32) in
            let offset = member.offset
            let (base, room) =
                try member.row.map { row throws(RenderingError) -> (Int, Int) in
                    switch lists[row.list] {
                    case let list? where (0..<list.count).contains(row.index): (list.base + row.index * list.stride, list.stride)
                    default: throw .refused(.init(.absent, at: name, row: row.index, stating: "\(name) has no row \(row.index) at \(row.list)"))
                    }
                } ?? (0, bytes.count)
            let width: Int
            let number: UInt32?
            switch member.content {
            case .field(let field): (width, number) = (MemoryLayout<UInt32>.size, fields.number(of: field))
            case .picture(let picture): (width, number) = unsafe (MemoryLayout<field_picture_slot>.size, picture.source == .content ? 0 : pictures.number(of: picture))
            case .following(let follower, let lanes, let scalar):
                try FieldLists.fit(follower.response.knots.count, stride: MemoryLayout<field_knot>.stride, at: name)
                try RenderingError.require((1...SIMD4<Float>.scalarCount).contains(lanes) && scalar.size > 0, .unfit, at: name, stating: "A control needs one to four numeric lanes")
                (width, number) = (lanes * Int(scalar.size), fields.number(of: follower.field))
            case .rows(_, let count, _): return (try RenderingError.require(lists[offset]?.base, or: .unmet(.requiredInput)), UInt32(count))
            case .refused: return (0, 0)
            }
            try RenderingError.require(offset >= 0 && offset <= room - width, .unfit, at: name, stating: "The control at \(offset) needs \(width) bytes of \(room)")
            let index = try RenderingError.require(number, or: .refused(.init(.missing, at: name, row: member.row?.index, stating: "\(name) has no input at \(offset)")))
            return (base + offset, index)
        }
        return FieldLists.Entry(type: type, record: self, size: size, alignment: alignment, positions: positions)
    }
}

// --- [LOWERING]

extension AuthoredRecord {
    package func lowered(
        behind heading: Self? = nil, under conditions: FieldConditions = .init(), types: FieldTypes = .shared,
        preparing prepare: (Field) throws(RenderingError) -> Field? = { _ throws(RenderingError) in nil }
    ) throws(RenderingError) -> LoweredRecord {
        let (whole, start) = heading.map { heading in (heading.followed(by: self), RecordArena.aligned(heading.bytes.count)) } ?? (self, 0)
        switch whole.members.first {
        case nil where conditions.measurements.isEmpty:
            try whole.refusal.map(RenderingError.refused)?.raise()
            try FieldLists.fit(whole.bytes.count, stride: 1, at: whole.name)
            return LoweredRecord(heading: whole.bytes.prefix(start), bytes: bytes, chain: Data(), kinds: 0, pictures: [], reach: 0, isMoving: false, readsContent: false)
        default: break
        }
        func attempt(_ current: FieldConditions) throws(RenderingError) -> Result<LoweredRecord, FieldRefusal> {
            let lists = try FieldLists(stating: [[(type: 0, record: whole)]], under: current, types: types)
            return Result { () throws(FieldRefusal) in
                try RecordArena.with { arena throws(FieldRefusal) in try lists.lists[0][0].record.lowered(from: start, through: lists, in: arena, under: current, types: types) }
            }
        }
        var current = conditions
        var result = try attempt(current)
        while case .failure(let refusal) = result, let eased = try current.eased(after: refusal, preparing: prepare) {
            current = eased
            result = try attempt(eased)
        }
        return try result.mapError(\.error).get()
    }

    private func lowered(from start: Int, through graphLists: FieldLists, in arena: RecordArena, under conditions: FieldConditions, types: FieldTypes) throws(FieldRefusal) -> LoweredRecord {
        let writer = RecordWriter(in: arena, pictures: graphLists.pictures)
        let fields = unsafe writer.nodes(graphLists.fields)
        let entry = graphLists.lists[0][0]
        let (own, lists) = unsafe writer.node(entry)
        let record = unsafe UnsafeMutableRawPointer(mutating: own.record)
        let results = OrderedSet(zip(members, entry.positions).lazy.compactMap { member, position in member.content.field == nil ? nil : position.number })
        let measurements = unsafe conditions.measurements.compactMap { measurement in
            unsafe graphLists.order.firstIndex(of: measurement.field).map { index in
                unsafe field_measurement(
                    field: UInt32(index + 1), measure: measurement.measure,
                    distribution: arena.copy(measurement.distribution, alignment: MemoryLayout<field_distribution>.alignment).bindMemory(to: field_distribution.self, capacity: 1))
            }
        }
        var graph = unsafe field_graph(
            fields: fields.first, field_count: fields.count, controls: own.controls, control_count: Int(own.control_count), results: arena.buffer(results), result_count: results.count,
            added: types.added(), added_count: types.count, measurements: arena.buffer(measurements), measurement_count: measurements.count, extent: conditions.extent, time: Float(conditions.time),
            shutter: Float(conditions.shutter))
        let storageLists = unsafe arena.buffer(lists)

        func lower(into chain: UnsafeMutableRawPointer? = nil, slots: UnsafeMutablePointer<field_picture_slot>? = nil, sized: field_lowered = .init()) throws(FieldRefusal) -> field_lowered {
            var storage = unsafe field_storage(
                record: record, lists: storageLists, list_count: lists.count, bytes: chain, capacity: Int(sized.bytes), pictures: slots, picture_capacity: Int(sized.pictures))
            let lowered = unsafe field_graph_lower(&graph, &storage)
            let index = Int(lowered.field) - 1
            try FieldRefusal.require(
                lowered.refusal == .none,
                .init(cause: lowered.refusal, field: graphLists.order.indices.contains(index) ? graphLists.order[index] : nil, reason: lowered.reason, entry: lowered.entry, part: lowered.part))
            return lowered
        }
        let sized = try graphLists.fields.isEmpty ? field_lowered() : lower()
        var chain = Data(count: Int(sized.bytes))
        let (lowered, numbered) = try withUnsafeTemporaryAllocation(of: field_picture_slot.self, capacity: Int(sized.pictures)) { slots throws(FieldRefusal) in
            let lowered =
                try unsafe chain.isEmpty && sized.pictures == 0
                ? sized : chain.withUnsafeMutableBytes { bytes throws(FieldRefusal) in try unsafe lower(into: bytes.baseAddress, slots: slots.baseAddress, sized: sized) }
            try FieldRefusal.require(lowered.bytes <= sized.bytes && lowered.pictures <= sized.pictures, .init(cause: .capacity))
            let numbered = try unsafe slots.prefix(Int(lowered.pictures)).map { slot throws(FieldRefusal) in try unsafe FieldRefusal.require(writer.picture(in: slot), or: .init(cause: .picture)) }
            return (lowered, numbered)
        }
        let bound = OrderedSet(numbered).union(members.lazy.compactMap(\.picture).filter { $0.source != .content })
        let laid = try unsafe packed(record, entry: entry, from: start, answering: results, pictures: bound)
        let kinds = lowered.bytes == 0 ? 0 : graphLists.fields.reduce(field_kind_bit(field_kind.value.rawValue)) { mask, field in mask | field_kind_bit(field.type) }
        return LoweredRecord(
            heading: laid.prefix(start), bytes: start == 0 ? laid : Data(laid.dropFirst(start)), chain: chain.prefix(Int(lowered.bytes)), kinds: kinds, pictures: bound.elements,
            reach: Double(lowered.reach), isMoving: lowered.moving != 0 || bound.contains(where: \.isMoving),
            readsContent: lowered.content != 0 || pictures.contains { picture in picture.source == .content })
    }

    @unsafe private func packed(
        _ record: UnsafeMutableRawPointer, entry: FieldLists.Entry, from start: Int, answering results: OrderedSet<UInt32>, pictures: OrderedSet<FieldPicture>
    ) throws(FieldRefusal) -> Data {
        var data = unsafe Data(bytes: record, count: entry.size)
        try zip(members, entry.positions).forEach { member, position throws(FieldRefusal) in
            let (offset, number) = position
            switch member.content {
            case .field(let field): data.store(try FieldRefusal.require(results.number(of: number), or: .init(cause: .order, field: field)), at: offset)
            case .picture(let picture):
                let slot = try picture.source == .content ? 0 : FieldRefusal.require(pictures.number(of: picture), or: .init(cause: .picture))
                unsafe data.store(field_picture_slot(texture: nil, path: nil, content: picture.holds, form: picture.form, slot: slot), at: offset)
            case .rows(_, _, let slot):
                data.store(UInt.zero, at: member.offset + slot.first)
                data.store(UInt32(offset - (member.offset < start ? 0 : start)), at: member.offset + slot.offset)
            case .following, .refused: return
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
