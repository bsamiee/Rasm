internal import Foundation
internal import MaterialsLayout
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe final class MaterialGraph {
    private struct FieldRow: Hashable {
        let field: Field
        let read: [UInt32]
        let surface: UInt32
    }

    private struct Place {
        var path = ""
        var offset = 0
        var list: (rows: UInt32, row: UInt32)?
        var isNested = false

        func inside(_ name: String, at offset: Int) -> Self {
            Self(path: path.isEmpty ? name : "\(path).\(name)", offset: self.offset + offset, list: list, isNested: isNested)
        }
    }

    @unsafe private struct Written {
        var entries: [material_entry] = []
        var controls: [field_control] = []

        init(entries: [material_entry] = [], controls: [field_control] = []) { unsafe (self.entries, self.controls) = (entries, controls) }

        init(_ parts: [Self]) { unsafe self.init(entries: parts.flatMap(\.entries), controls: parts.flatMap(\.controls)) }
    }

    private let library: MaterialLibrary
    private let textures: [FieldPicture: MaterialProgram.ImageBinding]
    private let arena = RecordArena()
    private var nodes = unsafe [material_node]()
    private var fields = unsafe [material_node]()
    private var placed: [ObjectIdentifier: UInt32] = [:]
    private var reached: [ObjectIdentifier: [UInt32: UInt32]] = [:]
    private var rows: [FieldRow: UInt32] = [:]
    private var adopted: [String: UInt32] = [:]

    init(in library: MaterialLibrary, drawing textures: [FieldPicture: MaterialProgram.ImageBinding]) { (self.library, self.textures) = (library, textures) }

    @unsafe func graph(of material: Material) throws(RenderingError) -> UnsafePointer<material_graph> {
        let body = sequence(first: material, next: \.before).reversed().first(where: \.isFormed)
        _ = try number(of: material)
        let formed = body.flatMap { body in placed[ObjectIdentifier(body)] } ?? 0
        let graph = unsafe material_graph(
            nodes: arena.list(nodes), count: nodes.count, formed: Int(formed), fields: arena.list(fields), field_count: fields.count, images: nil, image_count: 0, variants: nil, variant_count: 0)
        return unsafe UnsafePointer(arena.list([graph]).unsafelyUnwrapped)
    }

    // --- [ROWS]

    private func number(of material: Material) throws(RenderingError) -> UInt32 {
        switch placed[ObjectIdentifier(material)] {
        case let known?: return known
        case nil:
            let before = try material.before.map { body throws(RenderingError) in try number(of: body) } ?? 0
            let second = try material.second.map { other throws(RenderingError) in try number(of: other) } ?? 0
            let surfaces: [UInt32: UInt32] = [material.before, material.second].compactMap(\.self).reduce(into: [:]) { held, body in
                held.merge(reached[ObjectIdentifier(body)] ?? [:]) { nearest, _ in nearest }
            }
            unsafe nodes.append(try node(material.record, off: surfaces, before: before, second: second))
            let number = UInt32(nodes.count)
            placed[ObjectIdentifier(material)] = number
            reached[ObjectIdentifier(material)] = surfaces.merging([material.number: number]) { _, nearest in nearest }
            return number
        }
    }

    private func number(of field: Field, off surfaces: [UInt32: UInt32]) throws(RenderingError) -> UInt32 {
        let record = StatedRecord(field.record)
        let read = try (record.fields + record.controls.map(\.following.field)).map { read throws(RenderingError) in try number(of: read, off: surfaces) }
        let surface = try surface(readBy: record, off: surfaces)
        let row = FieldRow(field: field, read: read, surface: surface?.number ?? 0)
        switch rows[row] {
        case let known?: return known
        case nil:
            let node = try unsafe node(record, off: surfaces, before: 0, second: 0)
            unsafe surface.map { surface in unsafe UnsafeMutableRawPointer(mutating: node.record).storeBytes(of: surface.number, toByteOffset: surface.offset, as: UInt32.self) }
            unsafe fields.append(node)
            let number = UInt32(fields.count)
            rows[row] = number
            return number
        }
    }

    private func surface(readBy record: StatedRecord, off surfaces: [UInt32: UInt32]) throws(RenderingError) -> (number: UInt32, offset: Int)? {
        let member = library.stages[record.type]?.parameters.values.first { parameter in parameter.kind == .surface }
        let stated = member.flatMap { member in record.bytes.map { bytes in (named: bytes.number(at: member.offset), offset: member.offset) } }
        return switch stated {
        case nil: nil
        case let (named, offset)? where named == 0: (0, offset)
        case let (named, offset)?:
            switch surfaces[named] {
            case let number?: (number, offset)
            case nil: throw .functionNotFound([record.type])
            }
        }
    }

    // --- [RECORDS]

    @unsafe private func node(_ record: StatedRecord, off surfaces: [UInt32: UInt32], before: UInt32, second: UInt32) throws(RenderingError) -> material_node {
        let size = size(of: record)
        let held = unsafe arena.room(size)
        let written = try unsafe written(record, into: held, at: Place(), off: surfaces)
        return unsafe material_node(
            stage: text(record.type), place: nil, record: UnsafeRawPointer(held), standard: nil, size: size, controls: arena.list(written.controls), control_count: written.controls.count,
            held: nil, held_count: 0, entries: arena.list(written.entries), entry_count: written.entries.count, stated: nil, stated_count: 0, before: before, second: second)
    }

    private func size(of record: StatedRecord) -> Int { record.bytes?.count ?? library.stages[record.type]?.size ?? 0 }

    @unsafe private func written(_ record: StatedRecord, into held: UnsafeMutableRawPointer, at place: Place, off surfaces: [UInt32: UInt32]) throws(RenderingError) -> Written {
        let start = try unsafe laid(record, at: held + place.offset, in: place)
        let members = try unsafe record.members.map { member throws(RenderingError) in try unsafe written(member, of: record.type, into: held, at: place, off: surfaces) }
        let controls = try unsafe record.controls.map { control throws(RenderingError) in try unsafe followed(control, at: place, off: surfaces) }
        let entry = unsafe material_entry(place: text(place.path), name: record.name.map(text), base: record.preset.map(text), source: nil)
        return unsafe Written([start, Written(entries: record.name == nil && record.preset == nil ? [] : [entry], controls: controls)] + members)
    }

    @unsafe private func written(
        _ member: StatedRecord.Member, of type: String, into held: UnsafeMutableRawPointer, at place: Place, off surfaces: [UInt32: UInt32]
    ) throws(RenderingError) -> Written {
        let inside = place.inside(location(of: member, in: type), at: member.offset)
        let target = unsafe held + inside.offset
        switch member.content {
        case .bytes(let bytes): unsafe bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: target, count: bytes.count))
        case .field(let field): unsafe target.storeBytes(of: try number(of: field, off: surfaces), as: UInt32.self)
        case .surface(let named):
            switch surfaces[named] {
            case let number?: unsafe target.storeBytes(of: number, as: UInt32.self)
            case nil: throw .refused(RenderingError.Refusal(.unknown, at: inside.path, stating: "\(inside.path) names a surface its stage does not stand on"))
            }
        case .response(let stated): unsafe target.storeBytes(of: response(stated), as: field_response.self)
        case .guide(let following, let extent):
            var guide = unsafe material_guide()
            unsafe (guide.response, guide.field) = (response(following.response), try number(of: following.field, off: surfaces))
            unsafe (guide.lane, guide.extent) = (following.lane, extent)
            unsafe target.storeBytes(of: guide, as: material_guide.self)
        case .picture(let picture): unsafe target.storeBytes(of: try slot(of: picture), as: field_picture_slot.self)
        case .list(let rows, let count): unsafe list(count == 0 ? nil : arena.copy(rows), count: count, at: target)
        case .part(let part): return try unsafe written(part, into: held, at: inside, off: surfaces)
        case .rows(let records):
            try require(place.list == nil || !records.contains(where: \.hasControls), at: inside)
            let stride = records.first.map { row in size(of: row) } ?? 0
            let first = unsafe arena.room(records.count * stride)
            unsafe list(records.isEmpty ? nil : first, count: records.count, at: target)
            let parts = try unsafe records.enumerated().map { entry throws(RenderingError) in
                let list = place.list ?? (UInt32(inside.offset) + 1, UInt32(entry.offset))
                return try unsafe written(
                    entry.element, into: first + entry.offset * stride, at: Place(path: "\(inside.path)[\(entry.offset)]", offset: 0, list: list, isNested: place.list != nil), off: surfaces)
            }
            return unsafe Written(parts)
        }
        return Written()
    }

    @unsafe private func followed(_ control: FieldControl, at place: Place, off surfaces: [UInt32: UInt32]) throws(RenderingError) -> field_control {
        try require(place.list == nil || control.row == nil, at: place)
        let following = control.following
        let named: (rows: UInt32, row: UInt32)? = control.row.map { row in (UInt32(place.offset + row.list) + 1, UInt32(row.index)) }
        let list = named ?? place.list ?? (0, 0)
        return try unsafe field_control(
            response: response(following.response), field: number(of: following.field, off: surfaces), lane: following.lane, reach: following.reach,
            offset: UInt32(control.row == nil ? place.offset + control.offset : control.offset), lanes: UInt32(control.lanes), scalar: control.scalar, rows: list.rows, row: list.row)
    }

    @unsafe private func response(_ stated: FieldResponse) -> field_response {
        let knots = unsafe arena.list(stated.knots.map { knot in field_knot(at: knot.at, value: knot.value) }).map { first in unsafe UnsafePointer(first) }
        return unsafe field_response(knots: field_knot_rows(first: knots, count: UInt32(stated.knots.count), offset: 0), blend: stated.blend, measure: stated.measure)
    }

    @unsafe private func slot(of picture: FieldPicture) throws(RenderingError) -> field_picture_slot {
        var slot = unsafe field_picture_slot()
        unsafe slot.content = picture.holds
        switch picture.source {
        case .file(let url): unsafe slot.path = text(url.path(percentEncoded: false))
        case .texture(let texture): unsafe slot.texture = try library.opaque(texture)
        case .image, .content, .made:
            switch textures[picture] {
            case let drawn?: unsafe slot.texture = try library.opaque(drawn.texture)
            case nil: throw .unmet(.requiredInput)
            }
        }
        return unsafe slot
    }

    @unsafe private func list(_ first: UnsafeMutableRawPointer?, count: Int, at target: UnsafeMutableRawPointer) {
        let row = unsafe first.map { first in unsafe UnsafePointer(first.assumingMemoryBound(to: field_knot.self)) }
        unsafe target.storeBytes(of: field_knot_rows(first: row, count: UInt32(count), offset: 0), as: field_knot_rows.self)
    }

    private func location(of member: StatedRecord.Member, in type: String) -> String {
        let holding = library.stages[type]?.parameters.values.last { parameter in parameter.offset <= member.offset }
        return holding.map { parameter in
            let part = parameter.kind == .part ? parameter.part.flatMap { part in library.stages[part] } : nil
            let stride = part?.size ?? parameter.lanes * parameter.width
            let (index, offset) = stride == 0 ? (0, 0) : (member.offset - parameter.offset).quotientAndRemainder(dividingBy: stride)
            let name = parameter.count == 0 ? parameter.name : "\(parameter.name)[\(index)]"
            let inner: String? =
                switch (part, member.content) {
                case (nil, _): nil
                case (let part?, .part(let record)) where part.name == record.type: nil
                case (let part?, .part): part.name
                case (let part?, _): offset == 0 && size(of: member.content) >= part.size ? nil : part.name
                }
            return inner.map { part in "\(name).\(location(of: StatedRecord.Member(offset: offset, content: member.content), in: part))" } ?? name
        } ?? ""
    }

    private func require(_ fits: Bool, at place: Place) throws(RenderingError) {
        switch fits {
        case true: ()
        case false: throw .refused(RenderingError.Refusal(.unfit, at: place.path, stating: "\(place.path) lies in a list inside a list, where no control follows a field"))
        }
    }

    // --- [PRESETS]

    @unsafe private func laid(_ record: StatedRecord, at target: UnsafeMutableRawPointer, in place: Place) throws(RenderingError) -> Written {
        switch unsafe (record.bytes, record.preset.flatMap { preset in unsafe self.preset(preset, of: record.type) }) {
        case (let bytes?, _):
            unsafe bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: target, count: bytes.count))
            return Written()
        case (nil, let preset?):
            let node = unsafe preset.node.pointee
            let start = unsafe adopt(preset, named: "\(record.type).\(record.preset ?? "")")
            unsafe target.copyMemory(from: node.record, byteCount: node.size)
            unsafe renumber(record.type, at: target, by: start)
            let replaced = record.members.map { member in (name: location(of: member, in: record.type), bytes: member.offset..<(member.offset + size(of: member.content))) }
            let varied = record.controls.map { control in
                (list: control.row.map { row in row.list }, row: control.row.map { row in row.index }, bytes: span(control.offset, control.lanes, control.scalar))
            }
            let kept = unsafe UnsafeBufferPointer(start: node.controls, count: node.control_count).filter { control in
                let bytes = unsafe span(Int(control.offset), Int(control.lanes), control.scalar)
                let (list, row): (Int?, Int?) = unsafe control.rows == 0 ? (nil, nil) : (Int(control.rows) - 1, Int(control.row))
                return !replaced.contains { member in list.map { place in member.bytes.contains(place) } ?? member.bytes.overlaps(bytes) }
                    && !varied.contains { stated in stated.list == list && stated.row == row && stated.bytes.overlaps(bytes) }
            }
            try require(place.list == nil || kept.isEmpty || !place.isNested && kept.allSatisfy { control in unsafe control.rows == 0 }, at: place)
            let entries = unsafe UnsafeBufferPointer(start: node.entries, count: node.entry_count).compactMap { entry -> material_entry? in
                let named = unsafe String(cString: entry.place)
                return unsafe named.isEmpty || replaced.contains { member in named == member.name || named.hasPrefix("\(member.name).") || named.hasPrefix("\(member.name)[") }
                    ? nil : material_entry(place: text(place.path.isEmpty ? named : "\(place.path).\(named)"), name: entry.name, base: entry.base, source: entry.source)
            }
            return unsafe Written(entries: entries, controls: kept.map { control in unsafe moved(control, by: start, in: place) })
        case (nil, nil): throw .refused(RenderingError.Refusal(.unknown, at: place.path, stating: "\(record.type) has no preset \(record.preset ?? "")"))
        }
    }

    @unsafe private func preset(_ name: String, of type: String) -> material_preset? {
        var records: UnsafePointer<material_stage>?
        let count = unsafe library.runtime.library_stages_read(library.handle, &records)
        let stage = unsafe UnsafeBufferPointer(start: records, count: count).first { stage in unsafe String(cString: stage.name) == type }
        return unsafe stage.flatMap { stage in unsafe UnsafeBufferPointer(start: stage.presets, count: stage.preset_count).first { preset in unsafe String(cString: preset.name) == name } }
    }

    @unsafe private func adopt(_ preset: material_preset, named name: String) -> UInt32 {
        switch adopted[name] {
        case let known?: return known
        case nil:
            let start = UInt32(fields.count)
            let nodes = unsafe UnsafeBufferPointer(start: preset.fields, count: preset.field_count).map { field in
                let held = unsafe arena.room(field.size)
                unsafe held.copyMemory(from: field.record, byteCount: field.size)
                unsafe renumber(String(cString: field.stage), at: held, by: start)
                let controls = unsafe UnsafeBufferPointer(start: field.controls, count: field.control_count).map { control in unsafe moved(control, by: start, in: Place()) }
                let entries = unsafe UnsafeBufferPointer(start: field.entries, count: field.entry_count).filter { entry in unsafe entry.place.pointee != 0 }
                return unsafe material_node(
                    stage: field.stage, place: nil, record: UnsafeRawPointer(held), standard: nil, size: field.size, controls: arena.list(controls), control_count: controls.count, held: nil,
                    held_count: 0, entries: arena.list(entries), entry_count: entries.count, stated: nil, stated_count: 0, before: 0, second: 0)
            }
            unsafe fields.append(contentsOf: nodes)
            adopted[name] = start
            return start
        }
    }

    @unsafe private func moved(_ control: field_control, by start: UInt32, in place: Place) -> field_control {
        var next = unsafe control
        let list = place.list ?? (0, 0)
        unsafe next.field = control.field + start
        unsafe next.offset = control.rows == 0 ? control.offset + UInt32(place.offset) : control.offset
        unsafe (next.rows, next.row) = control.rows == 0 ? (list.rows, list.row) : (control.rows + UInt32(place.offset), control.row)
        return unsafe next
    }

    @unsafe private func renumber(_ type: String, at record: UnsafeMutableRawPointer, by start: UInt32) {
        library.stages[type]?.parameters.values.forEach { parameter in
            let part = parameter.part.flatMap { part in library.stages[part] }
            let stride = part?.size ?? parameter.lanes * parameter.width
            (0..<max(1, parameter.count)).forEach { index in
                let place = unsafe record + parameter.offset + index * stride
                switch parameter.kind {
                case .field: unsafe place.storeBytes(of: shifted(place.loadUnaligned(as: UInt32.self), by: start), as: UInt32.self)
                case .guide:
                    var guide = unsafe place.load(as: material_guide.self)
                    unsafe guide.field = shifted(guide.field, by: start)
                    unsafe place.storeBytes(of: guide, as: material_guide.self)
                case .part: unsafe renumber(part?.name ?? "", at: place, by: start)
                case .rows:
                    let rows = unsafe place.load(as: field_knot_rows.self)
                    let held = unsafe rows.first.map { first in
                        let copy = unsafe arena.room(Int(rows.count) * stride)
                        unsafe copy.copyMemory(from: UnsafeRawPointer(first), byteCount: Int(rows.count) * stride)
                        unsafe (0..<Int(rows.count)).forEach { row in unsafe renumber(part?.name ?? "", at: copy + row * stride, by: start) }
                        return unsafe copy
                    }
                    unsafe list(held, count: Int(rows.count), at: place)
                case .number, .color, .choice, .entry, .surface, .word, .picture, .response: ()
                }
            }
        }
    }

    private func span(_ offset: Int, _ lanes: Int, _ scalar: parameter_scalar) -> Range<Int> { offset..<(offset + lanes * Int(parameter_scalar_size(scalar))) }

    private func shifted(_ number: UInt32, by start: UInt32) -> UInt32 { number == 0 ? 0 : number + start }

    private func size(of content: StatedRecord.Content) -> Int {
        switch content {
        case .bytes(let bytes): bytes.count
        case .part(let part): size(of: part)
        case .field, .surface: MemoryLayout<UInt32>.size
        case .response: MemoryLayout<field_response>.size
        case .guide: MemoryLayout<material_guide>.size
        case .picture: MemoryLayout<field_picture_slot>.size
        case .list, .rows: MemoryLayout<field_knot_rows>.size
        }
    }

    @unsafe private func text(_ text: String) -> UnsafePointer<CChar> { unsafe UnsafePointer(arena.list(Array(text.utf8CString)).unsafelyUnwrapped) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StatedRecord {
    fileprivate var fields: [Field] {
        members.compactMap { member in
            switch member.content {
            case .field(let field): field
            case .bytes, .surface, .response, .guide, .picture, .list, .rows, .part: nil
            }
        }
    }
}

extension Data {
    fileprivate func number(at offset: Int) -> UInt32 { withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) } }
}

extension FieldPicture {
    var fileURL: URL? {
        switch source {
        case .file(let url): url
        case .content, .texture, .image, .made: nil
        }
    }
}
