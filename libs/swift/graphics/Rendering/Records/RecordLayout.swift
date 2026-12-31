internal import Algorithms
internal import Containers
internal import Encoding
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

    struct Condition: Equatable, Sendable {
        let name: String
        let place: Range<Int>
        let value: Int128

        @unsafe fileprivate func holds(in record: UnsafeRawBufferPointer) -> Bool { unsafe Field.whole(in: record, at: place, isSigned: value < 0) == value }
    }

    package struct Field: Editable, Equatable, Sendable {
        var name = ""
        var offset = 0
        let length: Int
        let scalar: Scalar
        var parameter: RecordParameter?
        var rows: Rows?
        var slot: Int?
        var absence: Range<Int>?
        var conditions: [Condition] = []

        var place: Range<Int> { offset..<(offset + length) }
        var cases: [RecordParameter.Case] { parameter?.cases ?? [] }
        var isFigure: Bool { scalar.isNumber && slot == nil }

        var isNamed: Bool {
            switch (scalar, parameter?.kind) {
            case (.integer, .word?): false
            case (.integer, _): cases.isEmpty && slot == nil
            default: false
            }
        }

        var number: parameter_scalar? {
            switch (scalar, length) {
            case (.real, 2): parameter_scalar_float16
            case (.real, 4): parameter_scalar_float32
            case (.integer(let bounds), 1) where bounds.lowerBound == 0: parameter_scalar_uint8
            case (.integer(let bounds), 2) where bounds.lowerBound == 0: parameter_scalar_uint16
            case (.integer(let bounds), 4): bounds.lowerBound == 0 ? parameter_scalar_uint32 : parameter_scalar_int32
            default: nil
            }
        }

        var limits: ClosedRange<Double> {
            let stated = parameter.flatMap { parameter in parameter.kind == .color ? nil : parameter.limits } ?? -.infinity ... .infinity
            return stored(stated.lowerBound)...stored(stated.upperBound)
        }

        func refusal(of number: Double, in record: String) -> RenderingError.Refusal? {
            scalar == .real && limits.contains(stored(number)) ? nil : parameter.flatMap { parameter in parameter.refusal(of: .number(number), at: "\(record).\(parameter.name)") }
        }

        private func stored(_ value: Double) -> Double {
            switch (scalar, length) {
            case (.real, 2): Double(Float16(value))
            case (.real, 4): Double(Float(value))
            default: value
            }
        }

        fileprivate func placed(in record: String, at start: Int) -> Self {
            with { field in
                field.name = RecordLayout.joined(record, field.name)
                field.offset += start
                field.slot = slot.map { slot in slot + start }
                field.absence = absence.map { part in (part.lowerBound + start)..<(part.upperBound + start) }
                field.conditions = conditions.map { condition in
                    Condition(name: RecordLayout.joined(record, condition.name), place: (condition.place.lowerBound + start)..<(condition.place.upperBound + start), value: condition.value)
                }
            }
        }

        fileprivate func holds(_ other: Self, at place: Int) -> Bool {
            switch (scalar, other.scalar) {
            case (.real, .real), (.integer, .integer): (offset, length) == (place, other.length)
            case (_, .sampler), (_, .allocation), (_, .address): (offset, length) == (place, MemoryLayout<UInt64>.size) && scalar != .real
            case (_, .opaque), (_, .unreflected): true
            default: false
            }
        }

        // --- [VALUES]

        @unsafe func value(in record: UnsafeRawBufferPointer, from start: Int = 0) -> JSONValue {
            let at = (offset - start)..<(offset - start + length)
            return switch (scalar, length) {
            case (.real, 2): unsafe .number(Double(record.loadUnaligned(fromByteOffset: at.lowerBound, as: Float16.self)))
            case (.real, 4): unsafe .number(Double(record.loadUnaligned(fromByteOffset: at.lowerBound, as: Float.self)))
            case (.real, _): unsafe .number(record.loadUnaligned(fromByteOffset: at.lowerBound, as: Double.self))
            case (.integer(let bounds), _): unsafe .integer(Self.whole(in: record, at: at, isSigned: bounds.lowerBound < 0))
            default: .null
            }
        }

        @unsafe fileprivate static func whole(in record: UnsafeRawBufferPointer, at place: Range<Int>, isSigned: Bool) -> Int128 {
            let bits = unsafe record[place].reversed().reduce(UInt64.zero) { bits, byte in bits << UInt8.bitWidth | UInt64(byte) }
            let unused = UInt64.bitWidth - UInt8.bitWidth * place.count
            return isSigned ? Int128(Int64(bitPattern: bits << unused) >> unused) : Int128(bits)
        }

        @unsafe func store(_ value: JSONValue, in record: UnsafeMutableRawBufferPointer) {
            let number = value.double ?? 0
            let bits: UInt64 =
                switch (scalar, length) {
                case (.real, 2): UInt64(Float16(number).bitPattern)
                case (.real, 4): UInt64(Float(number).bitPattern)
                case (.real, _): number.bitPattern
                default: UInt64(truncatingIfNeeded: value.whole ?? 0)
                }
            withUnsafeBytes(of: bits.littleEndian) { bytes in unsafe record[place].copyBytes(from: bytes.prefix(length)) }
        }

        @unsafe func stated(in record: UnsafeRawBufferPointer, from start: Int = 0) -> JSONValue {
            let value = unsafe value(in: record, from: start)
            return switch (scalar, length, value.double) {
            case (.real, 2, let number?): .stated(Double(Float16(number).description) ?? number)
            case (.real, 4, let number?): .stated(Float(number))
            case (.real, _, let number?): .stated(number)
            default: cases.stated(value.whole ?? 0, isCombined: parameter?.isCombined == true)
            }
        }

        func value(of stated: JSONValue, at place: String) throws(RenderingError) -> JSONValue {
            let value: JSONValue? =
                switch scalar {
                case .real: stated.stated.flatMap { number in !number.isNaN && stored(number).isFinite == number.isFinite ? .number(number) : nil }
                case .integer(let bounds):
                    (cases.isEmpty ? stated.whole : cases.number(stated, isCombined: parameter?.isCombined == true)).flatMap { number in bounds.contains(number) ? .integer(number) : nil }
                default: nil
                }
            let taken = cases.isEmpty ? "a number of its type" : "one of \(cases.map(\.name).joined(separator: ", "))"
            return try RenderingError.require(value, or: .refused(.init(.unfit, at: place, stating: "\(place) takes \(taken), and \(stated.text) is none")))
        }

        @unsafe fileprivate func hold(in record: UnsafeMutableRawBufferPointer, of name: () -> String) -> RenderingError.Refusal? {
            let value = unsafe value(in: UnsafeRawBufferPointer(record))
            let (number, limits) = (value.double ?? 0, limits)
            let isUnused: Bool = absence.map { (part: Range<Int>) -> Bool in unsafe record[part].allSatisfy { byte in byte == 0 } } ?? false
            let isHeld = isUnused || limits.contains(number)
            let nearest = min(max(number.isNaN ? 0 : number, limits.lowerBound), limits.upperBound)
            unsafe store(isHeld ? value : scalar == .real ? .number(nearest) : .integer(Int128(nearest)), in: record)
            func place() -> String { "\(name()).\(self.name)" }
            return isHeld ? nil : parameter?.refusal(of: value, at: place()) ?? .init(.invalid, at: place(), stating: "\(place()) is not a number")
        }
    }

    struct Member {
        let name: String
        let offset: Int
        let layout: RecordLayout
        var condition: Condition? = nil
        var isAbsentWhenZero = false
    }

    let size: Int
    let stride: Int
    let alignment: Int
    let isRecord: Bool
    package let refusal: RenderingError.Refusal?
    let fields: [Field]
    let leaves: [Field]
    let occupied: [Range<Int>]
    private(set) var parameters: OrderedDictionary<String, RecordParameter> = [:]

    init(size: Int, stride: Int, alignment: Int, isRecord: Bool, fields: [Field], leaves: [Field], refusal: RenderingError.Refusal? = nil) {
        (self.size, self.stride, self.alignment, self.isRecord, self.refusal) = (size, stride, alignment, isRecord, refusal)
        (self.fields, self.leaves) = refusal == nil ? (fields.sorted { one, other in one.offset < other.offset }, leaves) : ([], [])
        occupied = Array(RangeSet(self.leaves.lazy.map(\.place)).ranges)
    }

    static func joined(_ record: String, _ member: String) -> String { record.isEmpty || member.isEmpty || member.hasPrefix("[") ? record + member : "\(record).\(member)" }
}

// --- [COMPOSITION]

extension RecordLayout {
    init(_ scalar: Scalar, width: Int, count: Int = 1, size: Int? = nil, alignment: Int? = nil) {
        let lanes = (0..<count).map { lane in Field(offset: lane * width, length: width, scalar: scalar) }
        self.init(size: size ?? width * count, stride: size ?? width * count, alignment: alignment ?? max(width, 1), isRecord: false, fields: lanes, leaves: lanes)
    }

    init(refused refusal: RenderingError.Refusal, size: Int = 0, stride: Int = 0, alignment: Int = 1) {
        self.init(size: size, stride: stride, alignment: alignment, isRecord: false, fields: [], leaves: [], refusal: refusal)
    }

    init(members: [Member], size: Int? = nil, stride: Int, alignment: Int = 1) {
        func placed(_ fields: KeyPath<Self, [Field]>) -> [Field] {
            members.flatMap { member in
                member.layout[keyPath: fields].map { field in
                    field.placed(in: member.name, at: member.offset).with { field in
                        field.conditions += [member.condition].compactMap(\.self)
                        field.absence = member.isAbsentWhenZero ? member.offset..<(member.offset + member.layout.size) : field.absence
                    }
                }
            }
        }
        self.init(
            size: size ?? stride, stride: stride, alignment: alignment, isRecord: true, fields: placed(\.fields), leaves: placed(\.leaves),
            refusal: members.firstNonNil { member in member.layout.refusal.map { refusal in refusal.under(member.name) } })
    }

    init(repeating element: Self, count: Int, stride: Int? = nil) {
        let stride = stride ?? element.stride
        func repeated(_ fields: [Field]) -> [Field] { product(0..<count, fields).map { index, field in field.placed(in: "[\(index)]", at: index * stride) } }
        self.init(
            size: count * stride, stride: count * stride, alignment: element.alignment, isRecord: false, fields: repeated(element.fields), leaves: repeated(element.leaves), refusal: element.refusal)
    }

    init(checking members: [Member], size: Int, stride: Int, alignment: Int) throws(RenderingError) {
        try RenderingError.require(none: members.compactMap { member in member.layout.refusal?.under(member.name) })
        try RenderingError.require(Set(members.map(\.name)).count == members.count, .repeated, stating: "A record names each member once")
        let isInside = members.allSatisfy { member in member.offset >= 0 && member.layout.size >= 0 && member.offset <= size - member.layout.size }
        let apart = members.filter { member in member.condition == nil }.sorted { one, other in one.offset < other.offset }
        let isApart = apart.adjacentPairs().allSatisfy { one, other in one.offset + one.layout.size <= other.offset }
        try RenderingError.require(isInside && isApart && size <= stride, .unfit, stating: "Members must lie apart inside the \(size) bytes of their record")
        self.init(members: members, size: size, stride: stride, alignment: alignment)
    }

    func slot(holding rows: Rows? = nil) -> Self {
        let slot = Field(length: size, scalar: .opaque, rows: rows)
        return Self(size: size, stride: stride, alignment: alignment, isRecord: false, fields: [slot], leaves: leaves.map { leaf in leaf.with { $0.slot = 0 } }, refusal: refusal)
    }

    func described(by listed: [RecordParameter]) -> Self {
        let named = OrderedDictionary(listed.map { parameter in (parameter.name, parameter) }) { first, _ in first }
        func described(_ field: Field) -> Field { field.with { $0.parameter = named[field.name] ?? named[field.name.replacing(/(\[\d+\])+$/, with: "")] } }
        var layout = Self(size: size, stride: stride, alignment: alignment, isRecord: isRecord, fields: fields.map(described), leaves: leaves, refusal: refusal)
        layout.parameters = named
        return layout
    }
}

// --- [LANES]

extension RecordLayout {
    func lanes(in place: Range<Int>) -> ArraySlice<Field> {
        fields[fields.partitioningIndex { field in field.offset >= place.lowerBound }..<fields.partitioningIndex { field in field.offset >= place.upperBound }]
    }

    func field(at offset: Int) -> Field? {
        let found = lanes(in: offset..<(offset + 1))
        return found.count == 1 ? found.first : nil
    }

    @unsafe func active(in record: UnsafeRawBufferPointer, among fields: KeyPath<Self, [Field]> = \.fields) -> [Field] {
        self[keyPath: fields].filter { field in field.conditions.allSatisfy { condition in unsafe condition.holds(in: record) } }
    }

    package func unowned<Element: BitwiseCopyable>(in values: Span<Element>, supplying supplied: Set<Int> = []) -> [RenderingError.Refusal] {
        let borrowed = leaves.filter { leaf in leaf.scalar == .address && !supplied.contains(leaf.slot ?? leaf.offset) }
        return borrowed.isEmpty
            ? []
            : values.withUnsafeBufferPointer { rows in
                let bytes = UnsafeRawBufferPointer(rows)
                return product(0..<rows.count, borrowed).compactMap { index, leaf in
                    let start = index * MemoryLayout<Element>.stride + leaf.offset
                    let isEmpty = unsafe bytes[start..<(start + leaf.length)].allSatisfy { byte in byte == 0 }
                    return isEmpty ? nil : .init(.unfit, at: "\(Element.self).\(leaf.name)", row: index, stating: "\(leaf.name) borrows memory this record cannot keep")
                }
            }
    }

    // --- [COPIES]

    @unsafe static func copy<Element: BitwiseCopyable>(_ values: Span<Element>, into destination: UnsafeMutableRawBufferPointer) { unsafe Self(of: Element.self).copy(values, into: destination) }

    @unsafe private func copy<Element: BitwiseCopyable>(_ values: Span<Element>, into destination: UnsafeMutableRawBufferPointer) {
        let stride = MemoryLayout<Element>.stride
        let held = occupied.isEmpty ? [0..<MemoryLayout<Element>.size] : occupied
        let isDense = held == [0..<stride]
        let ranges = isDense ? [0..<(values.count * stride)] : product(0..<values.count, held).map { index, range in (index * stride + range.lowerBound)..<(index * stride + range.upperBound) }
        _ = unsafe destination.initializeMemory(as: UInt8.self, repeating: 0)
        values.withUnsafeBufferPointer { rows in
            ranges.forEach { range in unsafe UnsafeMutableRawBufferPointer(rebasing: destination[range]).copyMemory(from: UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(rows)[range])) }
        }
    }

    package func bytes<Element: BitwiseCopyable>(copying values: Span<Element>) -> [UInt8] {
        let length = values.count * MemoryLayout<Element>.stride
        return unsafe [UInt8](unsafeUninitializedCapacity: length) { bytes, count in
            unsafe copy(values, into: UnsafeMutableRawBufferPointer(bytes))
            count = length
        }
    }

    // --- [LIMITS]

    package func hold<Record: BitwiseCopyable>(_ record: inout Record) -> [RenderingError.Refusal] {
        withUnsafeMutableBytes(of: &record) { bytes in unsafe hold(in: bytes, at: String(describing: Record.self)) }
    }

    package func hold<Record: BitwiseCopyable>(_ records: inout [Record]) -> [RenderingError.Refusal] {
        records.withUnsafeMutableBytes { rows in unsafe hold(rows: rows, named: String(describing: Record.self)) }
    }

    @unsafe func hold(rows: UnsafeMutableRawBufferPointer, named name: String) -> [RenderingError.Refusal] {
        (0..<(isRecord ? rows.count / stride : 0)).flatMap { row in unsafe hold(in: UnsafeMutableRawBufferPointer(rebasing: rows[(row * stride)..<((row + 1) * stride)]), at: "\(name)[\(row)]") }
    }

    @unsafe func hold(in record: UnsafeMutableRawBufferPointer, at place: @autoclosure () -> String) -> [RenderingError.Refusal] {
        let held = unsafe active(in: UnsafeRawBufferPointer(record)).filter(\.isFigure).compactMap { field in unsafe field.hold(in: record, of: place) }
        return [refusal].compactMap(\.self) + held
    }

    // --- [COMPARISON]

    @unsafe func identity(of record: UnsafeRawBufferPointer) -> [Range<Int>] {
        unsafe active(in: record, among: \.leaves).filter { leaf in
            switch leaf.scalar {
            case .real, .integer, .sampler, .allocation: true
            case .opaque, .address, .unreflected: false
            }
        }.map(\.place)
    }

    func refusal(of host: Self, count: Int = .max, named binding: String) -> RenderingError.Requirement? {
        switch (isRecord && host.isRecord, stride == host.stride) {
        case (true, false): return .recordSize(binding: binding, host: host.stride, shader: stride)
        default:
            let period = stride > 0 && host.stride > 0 ? host.stride / stride.greatestCommonDivisor(with: host.stride) : 0
            return product(0..<min(period, count), fields.filter { field in field.length > 0 }).firstNonNil { index, field in
                let offset = field.offset + index * stride
                let place = offset % host.stride
                let held = host.leaves.filter { leaf in leaf.place.contains(place) }
                return held.contains { leaf in leaf.holds(field, at: place) } ? nil : .recordField(binding: binding, host: held.first?.name, shader: field.name, offset: offset)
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
