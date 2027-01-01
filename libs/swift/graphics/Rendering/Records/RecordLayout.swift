internal import Algorithms
internal import Containers
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import ParametersLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecordLayout: Equatable, Sendable {
    enum Scalar: Equatable, Sendable {
        case real
        case integer(ClosedRange<Int128>)
        case opaque
        case address
        case sampler
        case allocation
        case unreflected

        var isNumber: Bool {
            switch self {
            case .real, .integer: true
            case .opaque, .address, .sampler, .allocation, .unreflected: false
            }
        }

        static func whole<Number: FixedWidthInteger>(_: Number.Type) -> Self { .integer(Int128(Number.min)...Int128(Number.max)) }
    }

    package struct Rows: Equatable, Sendable {
        let first: Int
        let count: Int
        let offset: Int
        let row: RecordLayout
    }

    struct Condition: Hashable, Sendable {
        let name: String
        let place: Range<Int>
        let values: ClosedRange<Int128>

        fileprivate func holds(in record: RawSpan, selecting word: Int128? = nil) -> Bool { values.contains(word ?? Field.whole(in: record, at: place, isSigned: values.lowerBound < 0)) }
    }

    struct Group: Hashable, Sendable {
        let place: Range<Int>
        let required: Condition?
    }

    package struct Field: Editable, Equatable, Sendable {
        var name = ""
        var offset = 0
        let length: Int
        let scalar: Scalar
        var parameter: RecordParameter?
        var rows: Rows?
        var slot: Int?
        var groups: [Group] = []
        var conditions: [Condition] = []

        var place: Range<Int> { offset..<(offset + length) }
        var cases: [RecordParameter.Case] { parameter?.cases ?? [] }
        var isFigure: Bool { scalar.isNumber && slot == nil }

        fileprivate func borrows(in record: RawSpan) -> Bool { conditions.allSatisfy { condition in condition.holds(in: record) } && record.load(fromByteOffset: offset, as: UInt.self) != 0 }

        fileprivate func unowned(in type: String, row: Int) -> RenderingError.Refusal { .init(.unfit, at: "\(type).\(name)", row: row, stating: "\(name) borrows memory this record cannot keep") }

        var isNamed: Bool {
            switch (scalar, parameter?.kind) {
            case (.integer, .word?): false
            case (.integer, _): cases.isEmpty && parameter?.mask == nil && slot == nil
            default: false
            }
        }

        var number: parameter_scalar? {
            switch (scalar, length) {
            case (.real, 2): .float16
            case (.real, 4): .float32
            case (.integer(let bounds), 1) where bounds == 0...Int128(UInt8.max): .uint8
            case (.integer(let bounds), 2) where bounds.lowerBound == 0: .uint16
            case (.integer(let bounds), 4): bounds.lowerBound == 0 ? .uint32 : .int32
            default: nil
            }
        }

        var limits: ClosedRange<Double> {
            let stated = parameter.flatMap { parameter in parameter.kind == .color ? nil : parameter.limits } ?? -.infinity ... .infinity
            return stored(stated.lowerBound)...stored(stated.upperBound)
        }

        private func stored(_ value: Double) -> Double {
            switch (scalar, length) {
            case (.real, 2): Double(Float16(value))
            case (.real, 4): Double(Float(value))
            default: value
            }
        }

        fileprivate func placed(in member: Member) -> Self {
            let start = member.offset
            func shifted(_ range: Range<Int>) -> Range<Int> { (range.lowerBound + start)..<(range.upperBound + start) }
            func nested(_ condition: Condition) -> Condition { Condition(name: RecordLayout.joined(member.name, condition.name), place: shifted(condition.place), values: condition.values) }
            let counted = member.countedBy.map { count in Condition(name: count.name, place: count.place, values: (Int128(offset / count.stride) + 1)...Int128.max) }
            return with { field in
                field.name = RecordLayout.joined(member.name, name)
                field.offset += start
                field.slot = slot.map { $0 + start }
                let group = member.optional.map { stride, required in
                    let first = field.offset - offset % stride
                    return Group(place: first..<(first + stride), required: required)
                }
                field.groups = groups.map { group in Group(place: shifted(group.place), required: group.required.map(nested)) } + [group].compactMap(\.self)
                field.conditions = [member.condition, counted].compactMap(\.self) + conditions.map(nested)
            }
        }

        func holds(_ other: Self, at place: Int) -> Bool {
            switch (scalar, other.scalar) {
            case (.real, .real), (.integer, .integer), (.opaque, .opaque), (.integer, .opaque), (.integer, .sampler), (.integer, .allocation), (.integer, .address), (.allocation, .sampler),
                (.allocation, .allocation), (.sampler, .sampler), (.address, .address), (.address, .allocation):
                (offset, length) == (place, other.length)
            case (_, .unreflected): offset == place
            default: false
            }
        }

        func value(in record: RawSpan, from start: Int = 0) -> JSONValue {
            let at = (offset - start)..<(offset - start + length)
            return switch (scalar, length) {
            case (.real, 2): .number(Double(record.load(fromByteOffset: at.lowerBound, as: Float16.self)))
            case (.real, 4): .number(Double(record.load(fromByteOffset: at.lowerBound, as: Float.self)))
            case (.real, 8): .number(record.load(fromByteOffset: at.lowerBound, as: Double.self))
            case (.integer(let bounds), _): .integer(Self.whole(in: record, at: at, isSigned: bounds.lowerBound < 0))
            default: .null
            }
        }

        fileprivate static func whole(in record: RawSpan, at place: Range<Int>, isSigned: Bool) -> Int128 {
            func load<Word: FixedWidthInteger & SignedInteger & ConvertibleFromBytes>(_: Word.Type) -> Int128 where Word.Magnitude: ConvertibleFromBytes {
                isSigned ? Int128(record.load(fromByteOffset: place.lowerBound, as: Word.self)) : Int128(record.load(fromByteOffset: place.lowerBound, as: Word.Magnitude.self))
            }
            return switch place.count {
            case 1: load(Int8.self)
            case 2: load(Int16.self)
            case 4: load(Int32.self)
            default: load(Int64.self)
            }
        }

        func store(_ value: JSONValue, in record: inout MutableRawSpan, at place: @autoclosure () -> String? = nil, row: Int? = nil) -> RenderingError.Refusal? {
            func write<Number: BitwiseCopyable & ConvertibleToBytes>(_ number: Number?) -> Bool {
                switch number {
                case let number? where offset >= 0 && offset <= record.byteCount - MemoryLayout<Number>.size:
                    record.storeBytes(of: number, toByteOffset: offset, as: Number.self)
                    return true
                default: return false
                }
            }
            func real<Number: BinaryFloatingPoint & BitwiseCopyable & ConvertibleToBytes>(_: Number.Type) -> Bool {
                let source: Double? =
                    switch value {
                    case .number(let number): number
                    default: Double(exactly: value)
                    }
                return write(
                    source.flatMap { input in
                        let number = Number(input)
                        return input.isFinite == number.isFinite ? number : nil
                    })
            }
            func whole<Word: FixedWidthInteger & SignedInteger & FullyInhabited>(_: Word.Type, within limits: ClosedRange<Int128>) -> Bool where Word.Magnitude: FullyInhabited {
                func converted<Number: FixedWidthInteger>(_ type: Number.Type) -> Number? { value.whole(as: type).flatMap { limits.contains(Int128($0)) ? $0 : nil } }
                return limits.lowerBound < 0 ? write(converted(Word.self)) : write(converted(Word.Magnitude.self))
            }
            let written =
                switch (scalar, length) {
                case (.real, 2): real(Float16.self)
                case (.real, 4): real(Float.self)
                case (.real, 8): real(Double.self)
                case (.integer(let limits), 1): whole(Int8.self, within: limits)
                case (.integer(let limits), 2): whole(Int16.self, within: limits)
                case (.integer(let limits), 4): whole(Int32.self, within: limits)
                case (.integer(let limits), 8): whole(Int64.self, within: limits)
                default: false
                }
            func refusal(at path: String) -> RenderingError.Refusal { .init(.unfit, at: path, row: row, stating: "\(path) cannot represent \(value.text)") }
            return written ? nil : refusal(at: place() ?? name)
        }

        func stated(in record: RawSpan, from start: Int = 0) -> JSONValue {
            switch value(in: record, from: start) {
            case .number(let number): .stated(number)
            case .integer(let word): cases.stated(word, isCombined: parameter?.isCombined == true)
            default: .null
            }
        }

        func value(of source: JSONValue, at place: String) throws(RenderingError) -> JSONValue {
            let combined = parameter?.isCombined == true
            let value: JSONValue? =
                switch scalar {
                case .real: source.stated.flatMap { number in stored(number).isFinite == number.isFinite ? .number(number) : nil }
                case .integer(let bounds) where cases.isEmpty && !combined: source.listedInteger.flatMap { number in bounds.contains(number) ? .integer(number) : nil }
                case .integer(let bounds): .integer(try cases.number(source, isCombined: combined, at: place, fitting: bounds.contains))
                default: nil
                }
            let parsed = try RenderingError.require(value, or: .refused(.init(.unfit, at: place, stating: "\(place) cannot represent \(source.text)")))
            let refusal = combined ? parameter?.refusal(of: parsed, at: place) : nil
            try refusal.map(RenderingError.refused)?.raise()
            return parsed
        }

        func refusal(of number: Double, in record: String) -> RenderingError.Refusal? {
            scalar == .real && limits.contains(stored(number)) ? nil : parameter.flatMap { parameter in parameter.refusal(of: .number(number), at: "\(record).\(parameter.name)") }
        }

        @unsafe fileprivate func hold(in record: UnsafeMutableRawBufferPointer, of name: () -> String, row: Int?) -> RenderingError.Refusal? {
            let value = unsafe value(in: record.bytes)
            let limits = self.limits
            let correction: JSONValue?
            switch (value, scalar) {
            case (.integer(let number), .integer(let bounds)):
                let integers = parameter?.integerLimits
                let low = max(bounds.lowerBound, integers?.lowerBound ?? Int128(exactly: limits.lowerBound.rounded(.up)) ?? bounds.lowerBound)
                let high = min(bounds.upperBound, integers?.upperBound ?? Int128(exactly: limits.upperBound.rounded(.down)) ?? bounds.upperBound)
                let known = parameter?.mask.map { mask in max(number, 0) & mask } ?? number
                let held = min(max(known, low), high)
                correction = held == number ? nil : .integer(held)
            case (.number(let number), .real) where !limits.contains(number): correction = .number(min(max(number.isNaN ? 0 : number, limits.lowerBound), limits.upperBound))
            default: return nil
            }
            return correction.flatMap { held in
                var bytes = unsafe record.mutableBytes
                let place = RecordLayout.joined(name(), self.name)
                return switch (store(held, in: &bytes, at: place, row: row), value, parameter) {
                case (let failure?, _, _): failure
                case (nil, .integer, let parameter?): parameter.refusal(of: value, at: place, row: row)
                case (nil, .number(let number), _) where number.isNaN: .init(.invalid, at: place, row: row, stating: "\(place) is not a number")
                default: .init(value, outside: limits, at: place, titled: parameter?.title ?? self.name, row: row)
                }
            }
        }
    }

    struct Member {
        let name: String
        let offset: Int
        let layout: RecordLayout
        var condition: Condition? = nil
        var countedBy: (name: String, place: Range<Int>, stride: Int)?
        var optional: (stride: Int, required: Condition?)?
    }

    let size: Int
    let stride: Int
    let alignment: Int
    let isRecord: Bool
    package let refusal: RenderingError.Refusal?
    private(set) var fields: [Field]
    let leaves: [Field]
    let occupied: [Range<Int>]
    private let addresses: [Field]
    private let groups: Set<Group>
    private let hasFixedIdentity: Bool
    private(set) var parameters: OrderedDictionary<String, RecordParameter> = [:]

    init(size: Int, stride: Int, alignment: Int, isRecord: Bool, fields: [Field], leaves: [Field]? = nil, refusal: RenderingError.Refusal? = nil) {
        (self.size, self.stride, self.alignment, self.isRecord, self.refusal) = (size, stride, alignment, isRecord, refusal)
        func ordered(_ fields: [Field]) -> [Field] { refusal == nil ? fields.sorted { one, other in one.offset < other.offset } : [] }
        let fields = ordered(fields)
        self.fields = fields
        self.leaves = leaves.map(ordered) ?? fields
        occupied = Array(RangeSet(self.leaves.lazy.map(\.place)).ranges)
        addresses = self.leaves.filter { $0.scalar == .address }
        groups = Set(self.leaves.lazy.flatMap(\.groups))
        hasFixedIdentity = self.leaves.allSatisfy { leaf in leaf.conditions.isEmpty && leaf.scalar != .address && leaf.scalar != .opaque && leaf.scalar != .unreflected }
    }

    static func joined(_ record: String, _ member: String) -> String { record.isEmpty || member.isEmpty || member.hasPrefix("[") ? record + member : "\(record).\(member)" }
}

extension RecordLayout {
    init(_ scalar: Scalar, width: Int, count: Int = 1, size: Int? = nil, alignment: Int? = nil) {
        let lanes = (0..<count).map { lane in Field(offset: lane * width, length: width, scalar: scalar) }
        self.init(size: size ?? width * count, stride: size ?? width * count, alignment: alignment ?? max(width, 1), isRecord: false, fields: lanes)
    }

    init(refused refusal: RenderingError.Refusal, size: Int = 0, stride: Int = 0, alignment: Int = 1) {
        self.init(size: size, stride: stride, alignment: alignment, isRecord: false, fields: [], refusal: refusal)
    }

    init(members: [Member], size: Int? = nil, stride: Int, alignment: Int = 1) {
        func placed(_ fields: KeyPath<Self, [Field]>) -> [Field] { members.flatMap { member in member.layout[keyPath: fields].map { field in field.placed(in: member) } } }
        let separate = members.contains { member in member.layout.fields != member.layout.leaves }
        self.init(
            size: size ?? stride, stride: stride, alignment: alignment, isRecord: true, fields: placed(\.fields), leaves: separate ? placed(\.leaves) : nil,
            refusal: members.firstNonNil { member in member.layout.refusal.map { refusal in refusal.under(member.name) } })
    }

    init(repeating element: Self, count: Int, stride: Int? = nil) {
        let stride = stride ?? element.stride
        func repeated(_ fields: [Field]) -> [Field] {
            (0..<count).flatMap { index in
                let member = Member(name: "[\(index)]", offset: index * stride, layout: element)
                return fields.map { field in field.placed(in: member) }
            }
        }
        self.init(
            size: count * stride, stride: count * stride, alignment: element.alignment, isRecord: false, fields: repeated(element.fields),
            leaves: element.fields == element.leaves ? nil : repeated(element.leaves), refusal: element.refusal)
    }

    init(checking members: [Member], size: Int, stride: Int, alignment: Int) throws(RenderingError) {
        try members.firstNonNil { member in member.layout.refusal?.under(member.name) }.map(RenderingError.refused)?.raise()
        try RenderingError.require(Set(members.map(\.name)).count == members.count, .repeated, stating: "A record names each member once")
        let isInside = members.allSatisfy { member in !member.name.isEmpty && member.offset >= 0 && member.layout.size > 0 && member.offset <= size - member.layout.size }
        try RenderingError.require(!members.isEmpty && isInside && size <= stride, .unfit, stating: "The members must fit inside the \(size) bytes of their record")
        let ordered = members.sorted { one, other in one.offset < other.offset }
        let isApart = ordered.indices.allSatisfy { index in
            let member = ordered[index]
            return ordered[(index + 1)...].prefix { other in other.offset < member.offset + member.layout.size }.allSatisfy { other in
                switch (member.condition, other.condition) {
                case (let first?, let second?): first.name == second.name && first.place == second.place && !first.values.overlaps(second.values)
                default: false
                }
            }
        }
        try RenderingError.require(isApart, .unfit, stating: "Only mutually exclusive alternatives can share a record member's storage")
        self.init(members: members, size: size, stride: stride, alignment: alignment)
    }

    func slot(holding rows: Rows? = nil) -> Self {
        let slot = Field(length: size, scalar: .opaque, rows: rows)
        return Self(size: size, stride: stride, alignment: alignment, isRecord: false, fields: [slot], leaves: leaves.map { leaf in leaf.with { $0.slot = 0 } }, refusal: refusal)
    }

    func described(by listed: [RecordParameter]) -> Self {
        let named = OrderedDictionary(listed.map { parameter in (parameter.name, parameter) }) { first, _ in first }
        func described(_ field: Field) -> Field { field.with { $0.parameter = named[field.name] ?? named[field.name.replacing(/(\[\d+\])+$/, with: "")] } }
        var layout = self
        layout.fields = fields.map(described)
        layout.parameters = named
        return layout
    }

    // --- [INSPECTION]

    func lanes(in place: Range<Int>) -> ArraySlice<Field> {
        fields[fields.partitioningIndex { field in field.offset >= place.lowerBound }..<fields.partitioningIndex { field in field.offset >= place.upperBound }]
    }

    func field(at offset: Int) -> Field? {
        let found = fields[fields.partitioningIndex { $0.offset >= offset }..<fields.partitioningIndex { $0.offset > offset }]
        return found.count == 1 ? found.first : nil
    }

    func active(in record: RawSpan, among fields: KeyPath<Self, [Field]> = \.fields, selecting choices: [String: Int128]? = nil) -> [Field] {
        self[keyPath: fields].filter { field in field.conditions.allSatisfy { condition in condition.holds(in: record, selecting: choices?[condition.name]) } }
    }

    func unused(in record: RawSpan) -> Set<Group> {
        groups.isEmpty
            ? []
            : groups.subtracting(
                active(in: record, among: \.leaves).flatMap { leaf in
                    let populated = !leaf.groups.isEmpty && leaf.place.contains { offset in record[offset] != 0 }
                    return populated ? leaf.groups : leaf.groups.filter { group in group.required?.holds(in: record) == true }
                })
    }

    package func unowned<Element: BitwiseCopyable>(in values: Span<Element>, supplying supplied: Set<Int> = []) -> [RenderingError.Refusal] {
        let borrowed = addresses.filter { leaf in !supplied.contains(leaf.slot ?? leaf.offset) }
        return borrowed.isEmpty
            ? []
            : product(0..<values.count, borrowed).compactMap { index, leaf in
                let start = index * MemoryLayout<Element>.stride
                let record = unsafe values.bytes.extracting(start..<(start + size))
                return leaf.borrows(in: record) ? leaf.unowned(in: String(describing: Element.self), row: index) : nil
            }
    }

    func clearAddresses(in record: inout Data, named type: String, supplying offsets: @autoclosure () -> Set<Int>) -> [RenderingError.Refusal] {
        let borrowed = addresses.filter { leaf in leaf.borrows(in: record.bytes) }
        let supplied = borrowed.isEmpty ? [] : offsets()
        borrowed.forEach { leaf in record.store(UInt.zero, at: leaf.offset) }
        return borrowed.compactMap { leaf in supplied.contains(leaf.slot ?? leaf.offset) ? nil : leaf.unowned(in: type, row: 0) }
    }

    // --- [COPIES]

    @unsafe package static func copying<Row: BitwiseCopyable, Rows: BitwiseCopyable>(_ values: Span<Row>, into rows: inout Rows) throws(RenderingError) -> UInt32 {
        let limit = min(MemoryLayout<Rows>.size / MemoryLayout<Row>.stride, Int(UInt32.max))
        try RenderingError.require(values.count <= limit, .capacity(values.count, limit: limit))
        withUnsafeMutableBytes(of: &rows) { destination in
            let length = values.count * MemoryLayout<Row>.stride
            unsafe copy(values, into: UnsafeMutableRawBufferPointer(rebasing: destination.prefix(length)))
        }
        return UInt32(values.count)
    }

    @unsafe package static func read<Rows: BitwiseCopyable, Row: BitwiseCopyable>(_ rows: borrowing Rows, count: Int, as type: Row.Type) -> [Row] {
        withUnsafeBytes(of: rows) { source in
            let stride = MemoryLayout<Row>.stride
            return (0..<min(max(count, 0), source.count / stride)).map { index in unsafe source.loadUnaligned(fromByteOffset: index * stride, as: type) }
        }
    }

    @unsafe static func copy<Element: BitwiseCopyable>(_ values: Span<Element>, into destination: UnsafeMutableRawBufferPointer) { unsafe Self(of: Element.self).copy(values, into: destination) }

    @unsafe private func copy<Element: BitwiseCopyable>(_ values: Span<Element>, into destination: UnsafeMutableRawBufferPointer, owned: Bool = false) {
        let stride = MemoryLayout<Element>.stride
        let held = !owned && occupied.isEmpty ? [0..<MemoryLayout<Element>.size] : occupied
        let fixed = hasFixedIdentity || !owned && leaves.allSatisfy { leaf in leaf.conditions.isEmpty }
        let indices = 0..<values.count
        values.withUnsafeBytes { source in
            switch held.first {
            case let range? where fixed && range == 0..<stride: unsafe destination.copyMemory(from: source)
            default:
                _ = unsafe destination.initializeMemory(as: UInt8.self, repeating: 0)
                indices.forEach { index in
                    let base = index * stride
                    let ranges = unsafe fixed ? held : identity(of: source.bytes.extracting(base..<(base + size)), includingBorrowed: !owned)
                    ranges.forEach { range in
                        let place = (base + range.lowerBound)..<(base + range.upperBound)
                        unsafe destination[place].copyBytes(from: source[place])
                    }
                }
            }
        }
    }

    package func bytes<Element: BitwiseCopyable>(copying values: Span<Element>) -> [UInt8] {
        let length = values.count * MemoryLayout<Element>.stride
        return unsafe [UInt8](unsafeUninitializedCapacity: length) { bytes, count in
            unsafe copy(values, into: UnsafeMutableRawBufferPointer(bytes))
            count = length
        }
    }

    func owned<Element: BitwiseCopyable>(_ values: Span<Element>) -> Data {
        var bytes = Data(count: values.count * MemoryLayout<Element>.stride)
        unsafe bytes.withUnsafeMutableBytes { destination in unsafe copy(values, into: destination, owned: true) }
        return bytes
    }

    // --- [LIMITS]

    package func hold<Record: BitwiseCopyable>(_ record: inout Record) -> [RenderingError.Refusal] {
        withUnsafeMutableBytes(of: &record) { bytes in unsafe hold(in: bytes, at: String(describing: Record.self)) }
    }

    package func hold<Record: BitwiseCopyable>(_ records: inout [Record]) -> [RenderingError.Refusal] {
        records.withUnsafeMutableBytes { rows in unsafe hold(rows: rows, named: String(describing: Record.self)) }
    }

    @unsafe func hold(rows: UnsafeMutableRawBufferPointer, named name: String) -> [RenderingError.Refusal] {
        let count = isRecord && stride > 0 ? rows.count / stride : 0
        return [refusal].compactMap(\.self)
            + (0..<count).flatMap { row in unsafe hold(in: UnsafeMutableRawBufferPointer(rebasing: rows[(row * stride)..<((row + 1) * stride)]), at: "\(name)[\(row)]", row: row) }
    }

    @unsafe func hold(in record: UnsafeMutableRawBufferPointer, at place: @autoclosure () -> String, row: Int? = nil) -> [RenderingError.Refusal] {
        let unused = unsafe unused(in: record.bytes)
        let held = unsafe active(in: record.bytes).compactMap { field in unsafe field.isFigure && unused.isDisjoint(with: field.groups) ? field.hold(in: record, of: place, row: row) : nil }
        return [refusal].compactMap(\.self) + held
    }

    // --- [COMPARISON]

    func identity(of record: RawSpan, includingBorrowed: Bool = false) -> [Range<Int>] {
        hasFixedIdentity
            ? occupied
            : active(in: record, among: \.leaves).compactMap { leaf in
                switch leaf.scalar {
                case .real, .integer, .sampler, .allocation: leaf.place
                case .opaque, .address, .unreflected: includingBorrowed ? leaf.place : nil
                }
            }
    }

    func refusal(of host: Self, count: Int = .max, named binding: String) -> RenderingError.Requirement? {
        switch (isRecord && host.isRecord, stride == host.stride) {
        case (true, false): return .recordSize(binding: binding, host: host.stride, shader: stride)
        default:
            let period = stride > 0 && host.stride > 0 ? host.stride / stride.greatestCommonDivisor(with: host.stride) : 0
            return product(0..<min(period, count), fields.filter { field in field.length > 0 }).firstNonNil { index, field in
                let offset = field.offset + index * stride
                let place = offset % host.stride
                let start = host.leaves.partitioningIndex { leaf in leaf.offset >= place }
                let exact = host.leaves[start...].prefix { leaf in leaf.offset == place }
                let matches = exact.contains { leaf in leaf.holds(field, at: place) }
                return matches ? nil : .recordField(binding: binding, host: host.leaves.first { leaf in leaf.place.contains(place) }?.name, shader: field.name, offset: offset)
            }
        }
    }

    func references(in bytes: [UInt8]?) -> [Scalar] {
        fields.filter { field in
            switch (field.scalar, bytes) {
            case (.unreflected, _), (.sampler, nil), (.allocation, nil): true
            case (.sampler, let bytes?), (.allocation, let bytes?):
                stride == 0
                    || Swift.stride(from: field.offset, through: bytes.count - field.length, by: stride).contains { place in bytes[place..<(place + field.length)].contains { byte in byte != 0 } }
            default: false
            }
        }.map(\.scalar)
    }
}
