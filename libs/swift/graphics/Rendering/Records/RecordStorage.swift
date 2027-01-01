internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

package protocol MeasuredRecord { static var measuredLayout: RecordLayout { get } }

public struct RecordStorage<Record>: Sendable {
    public struct Member: Sendable {
        fileprivate let name: String
        fileprivate let offset: Int?
        fileprivate let layout: RecordLayout

        public init<Value: BitwiseCopyable>(_ name: String, _ path: KeyPath<Record, Value>, storage: RecordStorage<Value>? = nil) {
            (self.name, offset, layout) = (name, MemoryLayout<Record>.offset(of: path), storage?.layout ?? RecordLayout(of: Value.self))
        }
    }

    public let layout: RecordLayout

    @unsafe public init(generated declaration: String) where Record: BitwiseCopyable {
        let text = Data(declaration.utf8)
        let name = String(describing: Record.self)
        let (size, stride, alignment) = (MemoryLayout<Record>.size, MemoryLayout<Record>.stride, MemoryLayout<Record>.alignment)
        do throws(RenderingError) { layout = try RecordDeclaration.layout(reading: text, as: name, size: size, stride: stride, alignment: alignment) } catch {
            layout = RecordLayout(refused: error.refusal ?? .init(.malformed, at: name, stating: error.localizedDescription), size: size, stride: stride, alignment: alignment)
        }
    }

    public init(fields: [Member]) throws(RenderingError) where Record: BitwiseCopyable {
        let members = try fields.map { field throws(RenderingError) in
            let missing = RenderingError.refused(.init(.absent, at: field.name, stating: "\(field.name) is computed, so \(Record.self) stores no bytes for it"))
            return RecordLayout.Member(name: field.name, offset: try RenderingError.require(field.offset, or: missing), layout: field.layout)
        }
        layout = try RecordLayout(checking: members, size: MemoryLayout<Record>.size, stride: MemoryLayout<Record>.stride, alignment: MemoryLayout<Record>.alignment)
    }

    public init<let count: Int, Element: BitwiseCopyable>(repeating element: RecordStorage<Element>) throws(RenderingError) where Record == InlineArray<count, Element> {
        try element.layout.refusal.map(RenderingError.refused)?.raise()
        layout = RecordLayout(repeating: element.layout, count: count)
    }

    func answered(_ value: Record) -> (held: Record, refusals: [RenderingError.Refusal]) {
        var record = value
        let refusals = withUnsafeMutableBytes(of: &record) { bytes in unsafe layout.hold(in: bytes, at: String(describing: Record.self)) }
        return (record, refusals)
    }
}

private struct RecordDeclaration: Decodable {
    struct Record: Decodable {
        let size: Int
        let stride: Int
        let alignment: Int
        let fields: [Member]
        let parameters: [RecordParameter]?
    }

    struct Member: Decodable {
        enum Role: String, Decodable { case gpu, rows, picture }

        struct Alternative: Decodable {
            let path: String
            let value: JSONValue
        }

        let name: String
        let type: String
        let offset: Int
        let size: Int
        let alignment: Int
        let dimensions: [Int]?
        let strides: [Int]?
        let role: Role?
        let scalar: String?
        let lanes: Int?
        let pointer: Int?
        let counts: String?
        let reserved: Bool?
        let unused: Bool?
        let when: Alternative?

        var isSingle: Bool { dimensions == nil && reserved != true && lanes == nil }
        var lane: RecordLayout.Field? { scalar.flatMap { RecordLayout.Field.listed[$0] } }
    }

    let root: String
    let imported: String?
    let records: [String: Record]
    let parameters: [RecordParameter]

    static func layout(reading text: Data, as name: String, size: Int, stride: Int, alignment: Int) throws(RenderingError) -> RecordLayout {
        let declaration: Self = try RenderingError.catching(
            JSONDecoder().decode(Self.self, from: text),
            as: { (error: any Error) in
                let path = DesignParts.path(for: (error as? DecodingError)?.codingPath ?? [])
                return .refused(.init(.malformed, at: path.isEmpty ? nil : path, stating: "The listing cannot be read: \(error)"))
            })
        let root = declaration.root
        let record = try RenderingError.require(declaration.records[root], or: .refused(.init(.absent, at: root, stating: "The root record is missing")))
        let matches = declaration.imported.map { imported in imported == name } ?? (root.caseInsensitiveCompare(name) == .orderedSame)
        let measured = (record.size, record.stride, record.alignment) == (size, stride, alignment)
        try RenderingError.require(matches && measured, .unfit, at: name, stating: "The listing of \(name) measures another layout")
        return try declaration.layout(of: root).described(by: declaration.parameters)
    }

    private func layout(of type: String, within open: Set<String> = []) throws(RenderingError) -> RecordLayout {
        let record = try RenderingError.require(records[type], or: .refused(.init(.absent, at: type, stating: "The listing of \(root) measures no \(type)")))
        try RenderingError.require(!open.contains(type), .circular, at: type, stating: "\(type) contains itself")
        let path = open.union([type])
        let placed = record.fields.allSatisfy { member in
            member.offset >= 0 && member.size > 0 && member.size <= record.size && member.offset <= record.size - member.size && member.alignment > 0 && member.alignment.nonzeroBitCount == 1
                && member.alignment <= record.alignment && member.offset.isMultiple(of: member.alignment)
        }
        try RenderingError.require(
            placed && record.size > 0 && record.size == record.stride && record.alignment > 0 && record.alignment.nonzeroBitCount == 1, .unfit, stating: "\(type) has invalid storage")
        func place(of tag: Member, allowing value: Int128? = nil, or failure: RenderingError) throws(RenderingError) -> Range<Int> {
            try RenderingError.require(tag.isSingle && tag.pointer == nil && tag.when == nil, failure)
            return switch try number(tag, size: tag.size).fields[0].scalar {
            case .integer(let bounds) where value.map(bounds.contains) ?? (bounds.lowerBound == 0): tag.offset..<(tag.offset + tag.size)
            default: throw failure
            }
        }
        let counts = record.fields.filter { member in member.counts != nil }
        let members = try record.fields.filter { member in member.reserved != true }.map { member throws(RenderingError) in
            let condition = try member.when.map { when throws(RenderingError) in
                let unknown = RenderingError.refused(.init(.unknown, at: "\(type).\(member.name)", stating: "\(member.name) names no choice between its alternatives"))
                let tag = try RenderingError.require(record.fields.first { other in other.name == when.path }, or: unknown)
                let value = try RenderingError.require(when.value.listedInteger, or: unknown)
                return RecordLayout.Condition(name: when.path, place: try place(of: tag, allowing: value, or: unknown), values: value...value)
            }
            let layout = try layout(of: member, within: path)
            let counted = try counts.first { count in member.pointer == nil && count.counts == member.name }.map { count throws(RenderingError) in
                let path = "\(type).\(count.name)"
                let invalid = RenderingError.refused(.init(.unfit, at: path, stating: "\(path) needs an unsigned count of a fixed array"))
                return (name: count.name, place: try place(of: count, or: invalid), stride: try RenderingError.require(member.strides?.first, or: invalid))
            }
            let independent = member.unused == true && condition != nil && !record.fields.contains { other in other.offset == member.offset && other.name != member.name }
            let optional = member.unused == true ? (stride: member.strides?.last ?? member.size, required: independent ? condition : nil) : nil
            return RecordLayout.Member(name: member.name, offset: member.offset, layout: layout, condition: independent ? nil : condition, countedBy: counted, optional: optional)
        }
        return try RecordLayout(checking: members, size: record.size, stride: record.stride, alignment: record.alignment)
    }

    private func layout(of member: Member, within open: Set<String>) throws(RenderingError) -> RecordLayout {
        let dimensions = member.dimensions ?? []
        let strides = member.strides ?? []
        let invalid = RenderingError.refused(.init(.unfit, at: member.name, stating: "The dimensions of \(member.name) do not fit its storage"))
        try RenderingError.require(dimensions.count == strides.count && (member.pointer ?? 0) >= 0, invalid)
        let shape = zip(dimensions, strides)
        let size = try shape.folded(from: member.size) { bytes, dimension throws(RenderingError) in
            let (count, stride) = dimension
            try RenderingError.require(count > 0 && stride > 0 && Int128(count) * Int128(stride) == Int128(bytes), invalid)
            return stride
        }
        try RenderingError.require(records[member.type].map { (member.pointer ?? 0) > 0 || $0.size == size } != false, invalid)
        let element: RecordLayout =
            switch (member.role, member.pointer ?? 0, records[member.type]) {
            case (.rows?, 0, let list?): try layout(of: member.type, within: open).slot(holding: rows(in: list, within: open))
            case (.picture?, 0, .some): try layout(of: member.type, within: open).slot()
            case (_, 0, .some): try layout(of: member.type, within: open)
            case (_, 0, nil): try number(member, size: size)
            default: unsafe RecordLayout(.address, width: MemoryLayout<UnsafeRawPointer>.size)
            }
        try RenderingError.require(element.size == size, invalid)
        return shape.reversed().reduce(element) { inner, extent in RecordLayout(repeating: inner, count: extent.0, stride: extent.1) }
    }

    private func rows(in list: Record, within open: Set<String>) throws(RenderingError) -> RecordLayout.Rows {
        func member(_ name: String) throws(RenderingError) -> Member {
            try RenderingError.require(list.fields.first { member in member.name == name }, or: .refused(.init(.absent, at: name, stating: "A list of rows needs its \(name)")))
        }
        let first = try member("first")
        let count = try member("count")
        let offset = try member("offset")
        let scalar = [first, count, offset].allSatisfy(\.isSingle)
        let words = count.lane?.number == .uint32 && offset.lane?.number == .uint32
        try RenderingError.require(first.pointer == 1 && scalar && words, .unfit, at: first.type, stating: "A list needs a row pointer, count and offset")
        return .init(first: first.offset, count: count.offset, offset: offset.offset, row: try layout(of: first.type, within: open).described(by: records[first.type]?.parameters ?? []))
    }

    private func number(_ member: Member, size: Int) throws(RenderingError) -> RecordLayout {
        let lanes = member.lanes ?? 1
        let (scalar, width): (RecordLayout.Scalar, Int) =
            switch (member.role, member.lane) {
            case (.gpu?, let lane?) where lane.scalar == .whole(UInt64.self): (.allocation, MemoryLayout<MTLResourceID>.size)
            case (nil, let lane?): (lane.scalar, lane.scalar == .opaque ? size : lane.length)
            default: throw .refused(.init(.unknown, at: member.name, stating: "No representation is declared for \(member.name)"))
            }
        let packed = Int128(lanes) * Int128(width)
        let fits = packed == Int128(size) || lanes == 3 && Int128(size) == 4 * Int128(width)
        try RenderingError.require(lanes > 0 && fits, .unfit, at: member.name, stating: "\(lanes) lanes do not fill the \(size) bytes of \(member.name)")
        return RecordLayout(scalar, width: width, count: lanes, size: size, alignment: member.alignment)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASUREMENTS]

extension RecordLayout.Field {
    static let listed: [String: Self] = {
        func lane<Value>(_ type: Value.Type) -> Self { RecordLayout(measuring: type).fields[0] }
        return [
            "float16": lane(Float16.self), "float32": lane(Float.self), "float64": lane(Double.self), "bool": lane(Bool.self), "opaque": Self(length: 0, scalar: .opaque), "int8": lane(Int8.self),
            "int16": lane(Int16.self), "int32": lane(Int32.self), "int64": lane(Int64.self), "uint8": lane(UInt8.self), "uint16": lane(UInt16.self), "uint32": lane(UInt32.self),
            "uint64": lane(UInt64.self)
        ]
    }()
}

extension RecordLayout {
    public init<Element: BitwiseCopyable>(of type: Element.Type) { self.init(measuring: type) }

    init<Element>(measuring type: Element.Type) {
        func whole<Number: FixedWidthInteger>(_: Number.Type) -> Self { Self(.whole(Number.self), width: MemoryLayout<Number>.size) }
        func choice<Choice: NativeChoice>(_: Choice.Type) -> Self {
            let raw = Self(measuring: Choice.RawValue.self)
            return raw.size == MemoryLayout<Choice>.size ? raw : Self(refused: .init(.unfit, at: String(describing: type), stating: "\(type) does not store a \(Choice.RawValue.self)"))
        }
        func vector<Vector: SIMD>(_: Vector.Type) -> Self {
            let lane = Self(measuring: Vector.Scalar.self)
            return Self(
                lane.leaves.first?.scalar ?? .opaque, width: MemoryLayout<Vector.Scalar>.size, count: Vector.scalarCount, size: MemoryLayout<Vector>.size, alignment: MemoryLayout<Vector>.alignment)
        }
        self =
            switch type {
            case let type as any ListedRecord.Type: type.layout
            case let type as any MeasuredRecord.Type: type.measuredLayout
            case let type as any NativeChoice.Type: choice(type)
            case let type as any SIMD.Type: vector(type)
            case let type as any FixedWidthInteger.Type where type.bitWidth <= UInt64.bitWidth: whole(type)
            case is Float16.Type, is Float.Type, is Double.Type, is CGFloat.Type: Self(.real, width: MemoryLayout<Element>.size)
            case is Bool.Type: Self(.integer(0...1), width: MemoryLayout<Element>.size)
            default:
                Self(
                    refused: .init(.unknown, at: String(describing: type), stating: "\(type) declares no RecordStorage, so nothing knows where its members lie"), size: MemoryLayout<Element>.size,
                    stride: MemoryLayout<Element>.stride, alignment: MemoryLayout<Element>.alignment)
            }
    }

    fileprivate static func matrix<Column: SIMD & BitwiseCopyable>(_ count: Int, of column: Column.Type) -> Self { Self(repeating: Self(of: column), count: count) }
}

// --- [CONFORMANCES]

extension InlineArray: MeasuredRecord where Element: Copyable {
    package static var measuredLayout: RecordLayout { RecordLayout(repeating: RecordLayout(measuring: Element.self), count: count, stride: MemoryLayout<Element>.stride) }
}

extension MTLResourceID: MeasuredRecord { package static var measuredLayout: RecordLayout { RecordLayout(.allocation, width: MemoryLayout<Self>.size) } }
extension packed_float3: MeasuredRecord { package static var measuredLayout: RecordLayout { RecordLayout(.real, width: MemoryLayout<Float>.size, count: 3) } }
extension simd_float2x2: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(2, of: SIMD2<Float>.self) } }
extension simd_float2x3: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(2, of: SIMD3<Float>.self) } }
extension simd_float2x4: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(2, of: SIMD4<Float>.self) } }
extension simd_float3x2: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(3, of: SIMD2<Float>.self) } }
extension simd_float3x3: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(3, of: SIMD3<Float>.self) } }
extension simd_float3x4: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(3, of: SIMD4<Float>.self) } }
extension simd_float4x2: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(4, of: SIMD2<Float>.self) } }
extension simd_float4x3: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(4, of: SIMD3<Float>.self) } }
extension simd_float4x4: MeasuredRecord { package static var measuredLayout: RecordLayout { .matrix(4, of: SIMD4<Float>.self) } }
