internal import Algorithms
internal import Containers
@unsafe @preconcurrency internal import Metal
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

    struct Field: Equatable, Sendable {
        let name: String
        let offset: Int
        let length: Int
        let scalar: Scalar

        fileprivate func isNaN(in bytes: [UInt8]) -> Bool {
            let stored = bytes[offset..<(offset + length)]
            return switch length {
            case 2: Float16(bitPattern: stored.reversed().reduce(0) { bits, byte in bits << 8 | UInt16(byte) }).isNaN
            case 4: Float(bitPattern: stored.reversed().reduce(0) { bits, byte in bits << 8 | UInt32(byte) }).isNaN
            case 8: Double(bitPattern: stored.reversed().reduce(0) { bits, byte in bits << 8 | UInt64(byte) }).isNaN
            default: false
            }
        }

        fileprivate func holds(_ other: Self, at place: Int) -> Bool { !scalar.isNumber || !other.scalar.isNumber || (offset, length, scalar) == (place, other.length, other.scalar) }
    }

    indirect enum Content {
        case scalars(Scalar, width: Int, count: Int = 1)
        case members([(name: String, offset: Int, content: Self)])
        case array(Self, count: Int, stride: Int)

        fileprivate func fields(named name: String = "", at offset: Int = 0) -> [Field] {
            switch self {
            case .scalars(let scalar, let width, let count): (0..<count).map { Field(name: name, offset: offset + $0 * width, length: width, scalar: scalar) }
            case .members(let members): members.flatMap { $0.content.fields(named: name.isEmpty ? $0.name : "\(name).\($0.name)", at: offset + $0.offset) }
            case .array(let element, let count, let stride): (0..<count).flatMap { element.fields(named: "\(name)[\($0)]", at: offset + $0 * stride) }
            }
        }
    }

    private static let known = Mutex(BoundedCache<ObjectIdentifier, Self>())

    let stride: Int
    let isRecord: Bool
    let fields: [Field]

    init(_ content: Content, stride: Int) {
        switch content {
        case .array(let element, _, let stride): self.init(element, stride: stride)
        case .members(let members):
            switch members.first?.content {
            case .array? where members.count == 1: self.init(members[0].content, stride: stride)
            default: self.init(stride: stride, isRecord: true, fields: content.fields())
            }
        case .scalars: self.init(stride: stride, isRecord: false, fields: content.fields())
        }
    }

    private init(stride: Int, isRecord: Bool, fields: [Field]) {
        self.stride = stride
        self.isRecord = isRecord
        self.fields = fields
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

    package func unnumbered(in record: some BitwiseCopyable) -> RenderingError? {
        let bytes = withUnsafeBytes(of: record) { bytes in unsafe Array(bytes) }
        return fields.first { field in field.scalar == .real && field.isNaN(in: bytes) }.map { field in
            let name = String(describing: type(of: record))
            return .refused(.init(.invalid, at: "\(name).\(field.name)", stating: "\(field.name) of \(name) is not a number"))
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
    fileprivate init(_ prototype: Prototype) {
        func lanes<Vector: SIMD>(_: Vector) -> Self {
            .scalars(Vector.Scalar.self is any BinaryFloatingPoint.Type ? .real : .integer, width: MemoryLayout<Vector.Scalar>.size, count: Vector.scalarCount)
        }
        let size = prototype.measure.size
        switch (prototype.zero, prototype.shape) {
        case (let vector as any SIMD, _): self = lanes(vector)
        case (is any BinaryFloatingPoint, _): self = .scalars(.real, width: size)
        case (is any BinaryInteger, _), (is Bool, _): self = .scalars(.integer, width: size)
        case (_, (.enum?, true)) where [1, 2, 4, 8].contains(size): self = .scalars(.integer, width: size)
        case (_, (.struct?, _)), (_, (.tuple?, _)): self = Self.placed(prototype.fields, in: prototype) ?? .scalars(.opaque, width: size)
        default: self = .scalars(.opaque, width: size)
        }
    }

    private static func placed(_ children: [(name: String, value: Prototype)], in parent: Prototype) -> Self? {
        let start = parent.offset
        let offsets = children.map { $0.value.offset - start }
        let ends = zip(children, offsets).map { child, offset in offset + child.value.measure.size }
        let isOrdered = !children.isEmpty && zip([0] + ends, offsets + [parent.measure.size]).allSatisfy { end, next in end <= next }
        let isArray = children.count > 1 && children.allSatisfy { $0.name.hasPrefix(".") && type(of: $0.value.zero) == type(of: children[0].value.zero) }
        return switch (isOrdered, isArray) {
        case (false, _): nil
        case (true, true): .array(Self(children[0].value), count: children.count, stride: offsets[1])
        case (true, false): .members(zip(children, offsets).map { child, offset in (child.name, offset, Self(child.value)) })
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
