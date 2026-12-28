internal import Algorithms
internal import Containers
@unsafe @preconcurrency internal import Metal
package import ParametersLayout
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

    package struct Field: Equatable, Sendable {
        package let name: String
        package let offset: Int
        package let length: Int
        let scalar: Scalar
        let isSigned: Bool
        let limits: ClosedRange<Double>
        package let parameter: RecordParameter?
        let row: [RecordLayout]

        init(name: String, offset: Int, length: Int, scalar: Scalar, isSigned: Bool = false, parameter: RecordParameter? = nil, row: [RecordLayout] = []) {
            (self.name, self.offset, self.length, self.scalar) = (name, offset, length, scalar)
            (self.isSigned, self.parameter, self.row) = (isSigned, parameter, row)
            let stated = parameter.flatMap { parameter in parameter.kind == .color ? nil : parameter.limits } ?? -.infinity ... .infinity
            limits =
                switch (scalar, length) {
                case (.real, 2): Double(Float16(stated.lowerBound))...Double(Float16(stated.upperBound))
                case (.real, 4): Double(Float(stated.lowerBound))...Double(Float(stated.upperBound))
                case (_, _): stated
                }
        }

        package var place: Range<Int> { offset..<(offset + length) }
        package var isNumber: Bool { scalar == .real || scalar == .integer && length <= 4 }

        var number: parameter_scalar {
            switch (scalar, length) {
            case (.real, 2): parameter_scalar_float16
            case (.real, _): parameter_scalar_float32
            case (_, 1): parameter_scalar_uint8
            case (_, 2): parameter_scalar_uint16
            case (_, _): isSigned ? parameter_scalar_int32 : parameter_scalar_uint32
            }
        }

        fileprivate func holds(_ other: Self, at place: Int) -> Bool { !scalar.isNumber || !other.scalar.isNumber || (offset, length, scalar) == (place, other.length, other.scalar) }

        func holds(_ value: Double) -> Bool {
            let half = Double(sign: .plus, exponent: 8 * length - 1, significand: 1)
            return scalar == .real || value.rounded() == value && (isSigned ? -half..<half : 0..<(2 * half)).contains(value)
        }

        func shown(_ value: Double) -> Double {
            switch (scalar, length) {
            case (.real, 2): Double(Float16(value).description) ?? value
            case (.real, 4): Double(Float(value).description) ?? value
            case (_, _): value
            }
        }

        @unsafe package func value(in record: UnsafeRawBufferPointer) -> Double {
            let bits = unsafe record[place].reversed().reduce(UInt64.zero) { bits, byte in bits << 8 | UInt64(byte) }
            let unused = 64 - 8 * length
            return switch (scalar, length) {
            case (.real, 2): Double(Float16(bitPattern: UInt16(bits)))
            case (.real, 4): Double(Float(bitPattern: UInt32(bits)))
            case (.real, _): Double(bitPattern: bits)
            case (_, _): isSigned ? Double(Int64(bitPattern: bits << unused) >> unused) : Double(bits)
            }
        }

        @unsafe func store(_ value: Double, in record: UnsafeMutableRawBufferPointer) {
            let bits =
                switch (scalar, length) {
                case (.real, 2): UInt64(Float16(value).bitPattern)
                case (.real, 4): UInt64(Float(value).bitPattern)
                case (.real, _): value.bitPattern
                case (_, _): UInt64(bitPattern: Int64(value))
                }
            withUnsafeBytes(of: bits.littleEndian) { bytes in unsafe record[place].copyBytes(from: bytes.prefix(length)) }
        }

        @unsafe fileprivate func hold(in record: UnsafeMutableRawBufferPointer, within part: Range<Int>) -> Double? {
            let value = unsafe value(in: UnsafeRawBufferPointer(record))
            let nearest = min(max(value, limits.lowerBound), limits.upperBound)
            let isUnused = unsafe value == 0 && nearest != 0 && record[part].allSatisfy { byte in byte == 0 }
            let held = isUnused ? value : nearest
            unsafe store(held, in: record)
            return held == value || value == 0 || abs(value - held) <= abs(held) * 0x1p-22 ? nil : shown(value)
        }
    }

    indirect enum Content {
        case scalars(Scalar, width: Int, count: Int = 1, isSigned: Bool = false, stating: RecordParameter? = nil)
        case rows(RecordLayout, width: Int)
        case members([(name: String, offset: Int, content: Self)])
        case array(Self, count: Int, stride: Int)

        fileprivate static func numbers(_ scalar: parameter_scalar, count: Int, stating parameter: RecordParameter) -> Self {
            let isReal = [parameter_scalar_float32, parameter_scalar_float16].contains(scalar)
            return .scalars(isReal ? .real : .integer, width: Int(parameter_scalar_size(scalar)), count: count, isSigned: scalar == parameter_scalar_int32, stating: parameter)
        }

        fileprivate func fields(named name: String = "", at offset: Int = 0) -> [(field: Field, part: Range<Int>?)] {
            switch self {
            case .scalars(let scalar, let width, let count, let isSigned, let parameter):
                return (0..<count).map { lane in (field: Field(name: name, offset: offset + lane * width, length: width, scalar: scalar, isSigned: isSigned, parameter: parameter), part: nil) }
            case .rows(let row, let width): return [(field: Field(name: name, offset: offset, length: width, scalar: .opaque, row: [row]), part: nil)]
            case .members(let members):
                let inner = members.flatMap { member -> [(field: Field, part: Range<Int>?)] in
                    member.content.fields(named: name.isEmpty ? member.name : "\(name).\(member.name)", at: offset + member.offset)
                }
                let whole = offset..<inner.reduce(offset) { end, entry in max(end, entry.field.place.upperBound) }
                return inner.map { entry in (field: entry.field, part: entry.part ?? whole) }
            case .array(let element, let count, let stride): return (0..<count).flatMap { index in element.fields(named: "\(name)[\(index)]", at: offset + index * stride) }
            }
        }
    }

    private static let known = Mutex(BoundedCache<ObjectIdentifier, Self>())

    let stride: Int
    let isRecord: Bool
    package let fields: [Field]
    private let parts: [Range<Int>]

    init(_ content: Content, stride: Int) {
        switch content {
        case .array(let element, _, let stride): self.init(element, stride: stride)
        case .members(let members):
            switch members.first?.content {
            case .array? where members.count == 1: self.init(members[0].content, stride: stride)
            default: self.init(stride: stride, isRecord: true, content.fields())
            }
        case .scalars, .rows: self.init(stride: stride, isRecord: false, content.fields())
        }
    }

    package init(stride: Int, listing members: [(parameter: RecordParameter, scalar: parameter_scalar?, offset: Int, lanes: Int, count: Int, stride: Int)]) {
        let placed = members.map { member -> (name: String, offset: Int, content: Content) in
            let numbers = member.scalar.map { scalar in Content.numbers(scalar, count: member.lanes, stating: member.parameter) }
            let entry: Content = numbers ?? .scalars(.opaque, width: member.stride, stating: member.parameter)
            return (name: member.parameter.name, offset: member.offset, content: member.count == 0 ? entry : .array(entry, count: member.count, stride: member.stride))
        }
        self.init(stride: stride, isRecord: true, Content.members(placed).fields())
    }

    private init(stride: Int, isRecord: Bool, _ entries: [(field: Field, part: Range<Int>?)]) {
        (self.stride, self.isRecord) = (stride, isRecord)
        (fields, parts) = (entries.map { entry in entry.field }, entries.map { entry in entry.part ?? entry.field.place })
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

    func lanes(in place: Range<Int>) -> ArraySlice<Field> {
        fields[fields.partitioningIndex { field in field.offset >= place.lowerBound }..<fields.partitioningIndex { field in field.offset >= place.upperBound }]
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
        zip(fields, parts).compactMap { field, part in
            unsafe (field.isNumber ? field.hold(in: record, within: part) : nil).map { value in
                let name = "\(place()).\(field.name)"
                return field.parameter?.refusal(of: value, at: name) ?? .init(.invalid, at: name, stating: "\(name) is not a number")
            }
        }
    }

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
        func isSigned(_ type: Any.Type) -> Bool { (type as? any FixedWidthInteger.Type)?.isSigned == true }
        func lanes<Vector: SIMD>(_: Vector) -> Self {
            let isReal = Vector.Scalar.self is any BinaryFloatingPoint.Type
            return .scalars(isReal ? .real : .integer, width: MemoryLayout<Vector.Scalar>.size, count: Vector.scalarCount, isSigned: isSigned(Vector.Scalar.self), stating: parameter)
        }
        func rows<Rows: FieldRows>(_: Rows) -> RecordLayout { RecordLayout(of: Rows.Row.self) }
        let size = prototype.measure.size
        let isPicture = unsafe prototype.zero is field_picture_slot
        switch (prototype.zero, prototype.shape) {
        case (is any NativeChoice, _): self = .scalars(.integer, width: size, stating: parameter)
        case (let list as any FieldRows, _): self = .rows(rows(list), width: size)
        case _ where isPicture: self = .scalars(.opaque, width: size, stating: parameter)
        case (let vector as any SIMD, _): self = lanes(vector)
        case (is packed_float3, _): self = .scalars(.real, width: MemoryLayout<Float>.size, count: size / MemoryLayout<Float>.size, stating: parameter)
        case (is any BinaryFloatingPoint, _): self = .scalars(.real, width: size, stating: parameter)
        case (is any BinaryInteger, _), (is Bool, _): self = .scalars(.integer, width: size, isSigned: isSigned(type(of: prototype.zero)), stating: parameter)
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
