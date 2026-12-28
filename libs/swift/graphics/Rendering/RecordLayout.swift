internal import Algorithms
internal import Containers
@unsafe @preconcurrency internal import Metal
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct RecordLayout: Equatable, Sendable {
    enum Scalar: Equatable, Sendable {
        case real
        case integer
        case opaque
        case sampler
        case allocation
        case unreflected

        fileprivate var isNumber: Bool { self == .real || self == .integer }
    }

    struct Number: Equatable, Sendable {
        let place: Range<Int>
        let isReal: Bool
        let limits: ClosedRange<Double>
        private let part: Range<Int>

        private var length: Int { place.count }
        private var isSigned: Bool { limits.lowerBound.isFinite && limits.lowerBound < 0 }

        var scalar: parameter_scalar {
            switch (isReal, length) {
            case (true, 2): parameter_scalar_float16
            case (true, _): parameter_scalar_float32
            case (false, 1): parameter_scalar_uint8
            case (false, 2): parameter_scalar_uint16
            case (false, _): isSigned ? parameter_scalar_int32 : parameter_scalar_uint32
            }
        }

        fileprivate init?(_ field: Field, within part: Range<Int>? = nil) {
            let stated = field.parameter.flatMap { parameter in parameter.kind == .color ? nil : parameter.limits } ?? -.infinity ... .infinity
            switch (field.scalar, field.length) {
            case (.real, 2): limits = Double(Float16(stated.lowerBound))...Double(Float16(stated.upperBound))
            case (.real, 4): limits = Double(Float(stated.lowerBound))...Double(Float(stated.upperBound))
            case (.real, _), (.integer, ...4): limits = stated
            case (.integer, _), (.opaque, _), (.sampler, _), (.allocation, _), (.unreflected, _): return nil
            }
            (place, isReal, self.part) = (field.place, field.scalar == .real, part ?? field.place)
        }

        func shown(_ value: Double) -> Double {
            switch (isReal, length) {
            case (true, 2): Double(Float16(value).description) ?? value
            case (true, 4): Double(Float(value).description) ?? value
            case (true, _), (false, _): value
            }
        }

        func holds(_ value: Double) -> Bool {
            let half = Double(sign: .plus, exponent: 8 * length - 1, significand: 1)
            return isReal || value.rounded() == value && (isSigned ? -half..<half : 0..<(2 * half)).contains(value)
        }

        @unsafe func value(in record: UnsafeRawBufferPointer) -> Double {
            let bits = unsafe record[place].reversed().reduce(UInt64.zero) { bits, byte in bits << 8 | UInt64(byte) }
            let unused = 64 - 8 * length
            return switch (isReal, length) {
            case (true, 2): Double(Float16(bitPattern: UInt16(bits)))
            case (true, 4): Double(Float(bitPattern: UInt32(bits)))
            case (true, _): Double(bitPattern: bits)
            case (false, _): isSigned ? Double(Int64(bitPattern: bits << unused) >> unused) : Double(bits)
            }
        }

        @unsafe func store(_ value: Double, in record: UnsafeMutableRawBufferPointer) {
            let bits =
                switch (isReal, length) {
                case (true, 2): UInt64(Float16(value).bitPattern)
                case (true, 4): UInt64(Float(value).bitPattern)
                case (true, _): value.bitPattern
                case (false, _): UInt64(bitPattern: Int64(value))
                }
            withUnsafeBytes(of: bits.littleEndian) { bytes in unsafe record[place].copyBytes(from: bytes.prefix(length)) }
        }

        @unsafe fileprivate func hold(in record: UnsafeMutableRawBufferPointer) -> Double? {
            let value = unsafe value(in: UnsafeRawBufferPointer(record))
            let nearest = min(max(value, limits.lowerBound), limits.upperBound)
            let isUnused = unsafe value == 0 && nearest != 0 && record[part].allSatisfy { byte in byte == 0 }
            let held = isUnused ? value : nearest
            unsafe store(held, in: record)
            return held == value || value == 0 || abs(value - held) <= abs(held) * 0x1p-22 ? nil : shown(value)
        }
    }

    struct Field: Equatable, Sendable {
        let name: String
        let offset: Int
        let length: Int
        let scalar: Scalar
        var parameter: RecordParameter? = nil
        var row: [RecordLayout] = []

        var place: Range<Int> { offset..<(offset + length) }
        var number: Number? { Number(self) }

        fileprivate func holds(_ other: Self, at place: Int) -> Bool { !scalar.isNumber || !other.scalar.isNumber || (offset, length, scalar) == (place, other.length, other.scalar) }
    }

    indirect enum Content {
        case scalars(Scalar, width: Int, count: Int = 1, stating: RecordParameter? = nil)
        case rows(RecordLayout, width: Int)
        case members([(name: String, offset: Int, content: Self)])
        case array(Self, count: Int, stride: Int)

        fileprivate func fields(named name: String = "", at offset: Int = 0) -> [Field] {
            switch self {
            case .scalars(let scalar, let width, let count, let parameter): (0..<count).map { Field(name: name, offset: offset + $0 * width, length: width, scalar: scalar, parameter: parameter) }
            case .rows(let row, let width): [Field(name: name, offset: offset, length: width, scalar: .opaque, row: [row])]
            case .members(let members): members.flatMap { $0.content.fields(named: name.isEmpty ? $0.name : "\(name).\($0.name)", at: offset + $0.offset) }
            case .array(let element, let count, let stride): (0..<count).flatMap { element.fields(named: "\(name)[\($0)]", at: offset + $0 * stride) }
            }
        }
    }

    private static let known = Mutex(BoundedCache<ObjectIdentifier, Self>())

    let stride: Int
    let isRecord: Bool
    let fields: [Field]
    private let numbers: [Number?]

    init(_ content: Content, stride: Int) {
        switch content {
        case .array(let element, _, let stride): self.init(element, stride: stride)
        case .members(let members):
            switch members.first?.content {
            case .array? where members.count == 1: self.init(members[0].content, stride: stride)
            default: self.init(stride: stride, isRecord: true, fields: content.fields())
            }
        case .scalars, .rows: self.init(stride: stride, isRecord: false, fields: content.fields())
        }
    }

    private init(stride: Int, isRecord: Bool, fields: [Field]) {
        self.stride = stride
        self.isRecord = isRecord
        self.fields = fields
        numbers = zip(fields, Self.parts(of: fields)).map { field, part in Number(field, within: part) }
    }

    private static func parts(of fields: [Field]) -> [Range<Int>] {
        func owner(of name: some StringProtocol) -> String { name.lastIndex(of: ".").map { end in String(name[..<end]) } ?? "" }
        let extents = fields.reduce(into: [String: Range<Int>]()) { extents, field in
            sequence(first: owner(of: field.name)) { part in part.isEmpty ? nil : owner(of: part) }.forEach { part in
                extents[part] = extents[part].map { held in min(held.lowerBound, field.offset)..<max(held.upperBound, field.place.upperBound) } ?? field.place
            }
        }
        return fields.map { field in extents[owner(of: field.name)] ?? field.place }
    }

    public init<Element: BitwiseCopyable>(of type: Element.Type) {
        self = Self.known.value(forKey: ObjectIdentifier(type)) {
            let marks = (0..<2).map { place in Self.filled(Element.self) { offset in UInt8(truncatingIfNeeded: offset >> (8 * place)) } }
            return Self(Content(Prototype(zero: Self.filled(Element.self) { _ in 0 }, marks: marks)), stride: MemoryLayout<Element>.stride)
        }
    }

    private static func filled<Element: BitwiseCopyable>(_: Element.Type, with byte: (Int) -> UInt8) -> Element {
        withUnsafeTemporaryAllocation(of: Element.self, capacity: 1) { memory in
            unsafe UnsafeMutableRawBufferPointer(memory).copyBytes(from: (0..<MemoryLayout<Element>.stride).map(byte))
            return unsafe memory[0]
        }
    }

    func limits(at offset: Int) -> ClosedRange<Double> { zip(fields, numbers).first { field, _ in field.offset == offset }?.1?.limits ?? -.infinity ... .infinity }

    package func hold<Record: BitwiseCopyable>(_ record: inout Record, row: Int? = nil) -> [RenderingError.Refusal] {
        withUnsafeMutableBytes(of: &record) { bytes in unsafe hold(in: bytes, at: "\(String(describing: Record.self))\(row.map { row in "[\(row)]" } ?? "")") }
    }

    @unsafe func hold(in record: UnsafeMutableRawBufferPointer, at place: @autoclosure () -> String) -> [RenderingError.Refusal] {
        zip(fields.indices, numbers).compactMap { index, number in
            unsafe number?.hold(in: record).map { value in
                let (field, record) = (fields[index], place())
                return field.parameter?.refusal(of: value, at: "\(record).\(field.name)") ?? .init(.invalid, at: "\(record).\(field.name)", stating: "\(field.name) of \(record) is not a number")
            }
        }
    }

    package func hold<Record: BitwiseCopyable>(_ records: inout [Record]) -> [RenderingError.Refusal] { isRecord ? records.indices.flatMap { row in hold(&records[row], row: row) } : [] }

    // --- [COMPARISON]

    func refusal(of host: Self, count: Int = .max, named binding: String) -> RenderingError.Requirement? {
        switch (isRecord && host.isRecord, stride == host.stride) {
        case (true, false): return .recordSize(binding: binding, host: host.stride, shader: stride)
        case (true, true), (false, _):
            let period = stride > 0 && host.stride > 0 ? (1...host.stride).first { ($0 * stride).isMultiple(of: host.stride) } ?? 0 : 0
            return product(0..<min(period, count), fields.filter { $0.length > 0 }).firstNonNil { index, field in
                let offset = field.offset + index * stride
                let place = offset % host.stride
                let held = host.field(at: place)
                return held?.holds(field, at: place) == true ? nil : .recordField(binding: binding, host: held?.name, shader: field.name, offset: offset)
            }
        }
    }

    private func field(at offset: Int) -> Field? {
        let end = fields.partitioningIndex { $0.offset > offset }
        return fields.prefix(end).last.flatMap { offset < $0.offset + $0.length ? $0 : nil }
    }

    func references(in bytes: [UInt8]?) -> [Scalar] {
        fields.filter { field in
            switch (field.scalar, bytes) {
            case (.unreflected, _), (.sampler, nil), (.allocation, nil): true
            case (.sampler, let bytes?), (.allocation, let bytes?):
                stride == 0 || Swift.stride(from: field.offset, through: bytes.count - field.length, by: stride).contains { place in bytes[place..<(place + field.length)].contains { $0 != 0 } }
            case (.real, _), (.integer, _), (.opaque, _): false
            }
        }.map(\.scalar)
    }
}

// --- [HOST] ----------------------------------------------------------------------------

private struct Prototype {
    let zero: Any
    let marks: [Any]

    var measure: (size: Int, stride: Int) {
        func measure<Value>(_: Value.Type) -> (size: Int, stride: Int) { (MemoryLayout<Value>.size, MemoryLayout<Value>.stride) }
        return _openExistential(type(of: zero), do: measure)
    }

    var offset: Int {
        func first<Value>(_ value: Value) -> Int { withUnsafeBytes(of: value) { bytes in unsafe bytes.first.map(Int.init) ?? 0 } }
        return marks.enumerated().reduce(0) { offset, mark in offset | _openExistential(mark.element, do: first) << (8 * mark.offset) }
    }

    var shape: (style: Mirror.DisplayStyle?, isPlain: Bool) {
        let mirror = Mirror(reflecting: zero)
        return (mirror.displayStyle, mirror.children.isEmpty)
    }

    var fields: [(name: String, value: Self)] {
        let marked = marks.map { mark in Array(Mirror(reflecting: mark).children) }
        return Mirror(reflecting: zero).children.enumerated().map { index, child in (child.label ?? "", Self(zero: child.value, marks: marked.map { children in children[index].value })) }.filter {
            field in field.value.measure.size > 0
        }
    }
}

extension RecordLayout.Content {
    fileprivate init(_ prototype: Prototype, stating parameter: RecordParameter? = nil) {
        func lanes<Vector: SIMD>(_: Vector) -> Self {
            .scalars(Vector.Scalar.self is any BinaryFloatingPoint.Type ? .real : .integer, width: MemoryLayout<Vector.Scalar>.size, count: Vector.scalarCount, stating: parameter)
        }
        func rows<Rows: FieldRows>(_: Rows) -> RecordLayout { RecordLayout(of: Rows.Row.self) }
        let size = prototype.measure.size
        let isPicture = unsafe prototype.zero is field_picture_slot
        switch (prototype.zero, prototype.shape) {
        case (is any NativeChoice, _): self = .scalars(.integer, width: size, stating: parameter)
        case (let list as any FieldRows, _): self = .rows(rows(list), width: size)
        case _ where isPicture: self = .scalars(.opaque, width: size, stating: parameter)
        case (let vector as any SIMD, _): self = lanes(vector)
        case (is any BinaryFloatingPoint, _): self = .scalars(.real, width: size, stating: parameter)
        case (is any BinaryInteger, _), (is Bool, _): self = .scalars(.integer, width: size, stating: parameter)
        case (_, (.enum?, true)) where [1, 2, 4, 8].contains(size): self = .scalars(.integer, width: size, stating: parameter)
        case (_, (.struct?, _)), (_, (.tuple?, _)): self = Self.placed(prototype.fields, in: prototype, stating: parameter) ?? .scalars(.opaque, width: size)
        default: self = .scalars(.opaque, width: size)
        }
    }

    private static func placed(_ children: [(name: String, value: Prototype)], in parent: Prototype, stating parameter: RecordParameter?) -> Self? {
        let listed = (type(of: parent.zero) as? any ListedRecord.Type).map(RecordParameter.listed(by:))
        let start = parent.offset
        let offsets = children.map { $0.value.offset - start }
        let ends = zip(children, offsets).map { child, offset in offset + child.value.measure.size }
        let isOrdered = !children.isEmpty && zip([0] + ends, offsets + [parent.measure.size]).allSatisfy { end, next in end <= next }
        let isArray = children.count > 1 && children.allSatisfy { $0.name.hasPrefix(".") && type(of: $0.value.zero) == type(of: children[0].value.zero) }
        return switch (isOrdered, isArray) {
        case (false, _): nil
        case (true, true): .array(Self(children[0].value, stating: parameter), count: children.count, stride: offsets[1])
        case (true, false): .members(zip(children, offsets).map { child, offset in (child.name, offset, Self(child.value, stating: listed == nil ? parameter : listed?[child.name])) })
        }
    }
}

// --- [SHADER] --------------------------------------------------------------------------

extension RecordLayout.Content {
    init(_ type: MTLDataType, structure: MTLStructType? = nil, array: MTLArrayType? = nil) {
        switch (type, structure, array) {
        case (.struct, let structure?, _):
            self = .members(structure.members.map { member in (member.name, member.offset, Self(member.dataType, structure: member.structType(), array: member.arrayType())) })
        case (.array, _, let array?): self = .array(Self(array.elementType, structure: array.elementStructType(), array: array.element()), count: array.arrayLength, stride: array.stride)
        case (.struct, nil, _), (.array, _, nil), (.none, _, _): self = .scalars(.unreflected, width: 0)
        case (.sampler, _, _): self = .scalars(.sampler, width: MemoryLayout<MTLResourceID>.size)
        case (.pointer, _, _), (.texture, _, _), (.visibleFunctionTable, _, _), (.intersectionFunctionTable, _, _), (.primitiveAccelerationStructure, _, _), (.instanceAccelerationStructure, _, _),
            (.tensor, _, _), (.indirectCommandBuffer, _, _), (.renderPipeline, _, _), (.computePipeline, _, _):
            self = .scalars(.allocation, width: MemoryLayout<MTLResourceID>.size)
        default: self = Self.vector(type) ?? Self.matrix(type) ?? .scalars(.opaque, width: 0)
        }
    }

    private static func vector(_ type: MTLDataType) -> Self? {
        let families: [(first: MTLDataType, scalar: RecordLayout.Scalar, width: Int)] = [
            (.float, .real, 4), (.half, .real, 2), (.bfloat, .opaque, 2), (.int, .integer, 4), (.uint, .integer, 4), (.short, .integer, 2), (.ushort, .integer, 2), (.char, .integer, 1),
            (.uchar, .integer, 1), (.bool, .integer, 1), (.long, .integer, 8), (.ulong, .integer, 8)
        ]
        return families.firstNonNil { first, scalar, width in
            let index = Int(type.rawValue) - Int(first.rawValue)
            return (0..<4).contains(index) ? .scalars(scalar, width: width, count: index + 1) : nil
        }
    }

    private static func matrix(_ type: MTLDataType) -> Self? {
        let families: [(first: MTLDataType, width: Int)] = [(.float2x2, 4), (.half2x2, 2)]
        return families.firstNonNil { first, width in
            let index = Int(type.rawValue) - Int(first.rawValue)
            let rows = index % 3 + 2
            return (0..<9).contains(index) ? .array(.scalars(.real, width: width, count: rows), count: index / 3 + 2, stride: (rows == 3 ? 4 : rows) * width) : nil
        }
    }
}

extension RecordLayout {
    init(_ binding: any MTLBufferBinding) {
        let pointer = binding.bufferPointerType
        let type = binding.bufferDataType == .none ? pointer?.elementType ?? .none : binding.bufferDataType
        let content = Content(type, structure: binding.bufferStructType ?? pointer?.elementStructType(), array: pointer?.elementArrayType())
        let layout = Self(content, stride: binding.bufferDataSize)
        let isUnstated = pointer?.elementIsArgumentBuffer == true && type != .struct && type != .array && layout.references(in: nil).isEmpty
        self = isUnstated ? Self(.scalars(.unreflected, width: 0), stride: binding.bufferDataSize) : layout
    }
}

final class ReflectedRecords: Sendable {
    private struct Entry: Sendable {
        let binding: any MTLBufferBinding
        let layout: RecordLayout
        var accepted: (host: RecordLayout, count: Int)?
    }

    static let shared = ReflectedRecords(capacity: 1_024)

    private let entries: Mutex<BoundedCache<ObjectIdentifier, Entry>>

    init(capacity: Int) { entries = Mutex(BoundedCache(capacity: capacity)) }

    func layout(of binding: any MTLBufferBinding, holding host: RecordLayout?, bytes: Int?) throws(RenderingError) -> RecordLayout {
        let key = ObjectIdentifier(binding)
        let entry = entries.value(forKey: key) { Entry(binding: binding, layout: RecordLayout(binding)) }
        let count = bytes.map { $0 / max(entry.layout.stride, 1) } ?? .max
        switch (host, entry.accepted) {
        case (nil, _): ()
        case (let host?, let accepted?) where accepted.host == host && count <= accepted.count: ()
        case (let host?, _):
            switch entry.layout.refusal(of: host, count: count, named: binding.name) {
            case let refusal?: throw .unmet(refusal)
            case nil: entries.withLock { _ = $0.insert(Entry(binding: binding, layout: entry.layout, accepted: (host, count)), forKey: key) }
            }
        }
        return entry.layout
    }
}
