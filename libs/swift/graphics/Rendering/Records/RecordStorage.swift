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

    @unsafe public init(generated declaration: StaticString) where Record: BitwiseCopyable {
        let text = unsafe Data(bytes: declaration.utf8Start, count: declaration.utf8CodeUnitCount)
        let (size, stride, alignment) = (MemoryLayout<Record>.size, MemoryLayout<Record>.stride, MemoryLayout<Record>.alignment)
        let name = String(describing: Record.self)
        let measured = Result { () throws(RenderingError) -> RecordLayout in
            let read = try RecordDeclaration.layout(reading: text)
            try RenderingError.require((read.size, read.stride, read.alignment) == (size, stride, alignment), .unfit, at: name, stating: "The listing of \(name) measures another layout")
            return read
        }
        layout =
            switch measured {
            case .success(let read): read
            case .failure(let error): RecordLayout(refused: error.refusal ?? .init(.malformed, at: name, stating: error.localizedDescription), size: size, stride: stride, alignment: alignment)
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
        try RenderingError.require(none: [element.layout.refusal].compactMap(\.self))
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
            let value: String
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
        let reserved: Bool?
        let unused: Bool?
        let when: Alternative?
    }

    let root: String
    let records: [String: Record]
    let parameters: [RecordParameter]

    static func layout(reading text: Data) throws(RenderingError) -> RecordLayout {
        let declaration = try RenderingError.bridging(
            as: { error in .refused(.init(.malformed, stating: "The listing cannot be read: \(error)")) }, { try JSONDecoder().decode(Self.self, from: text) })
        return try declaration.layout(of: declaration.root).described(by: declaration.parameters)
    }

    private func layout(of type: String, within open: Set<String> = []) throws(RenderingError) -> RecordLayout {
        let record = try RenderingError.require(records[type], or: .refused(.init(.absent, at: type, stating: "The listing of \(root) measures no \(type)")))
        try RenderingError.require(!open.contains(type), .circular, at: type, stating: "\(type) contains itself")
        let members = try record.fields.filter { member in member.reserved != true }.map { member throws(RenderingError) in
            let condition = try member.when.map { when throws(RenderingError) in
                let unknown = RenderingError.refused(.init(.unknown, at: "\(type).\(member.name)", stating: "\(member.name) names no choice between its alternatives"))
                let tag = try RenderingError.require(record.fields.first { other in other.name == when.path }, or: unknown)
                return RecordLayout.Condition(name: when.path, place: tag.offset..<(tag.offset + tag.size), value: try RenderingError.require(Int128(when.value), or: unknown))
            }
            return RecordLayout.Member(
                name: member.name, offset: member.offset, layout: try layout(of: member, within: open.union([type])), condition: condition, isAbsentWhenZero: member.unused == true)
        }
        return try RecordLayout(checking: members, size: record.size, stride: record.stride, alignment: record.alignment)
    }

    private func layout(of member: Member, within open: Set<String>) throws(RenderingError) -> RecordLayout {
        let element: RecordLayout =
            switch (member.role, member.pointer ?? 0, records[member.type]) {
            case (.rows?, 0, let list?): try layout(of: member.type, within: open).slot(holding: rows(in: list, within: open))
            case (.picture?, 0, .some): try layout(of: member.type, within: open).slot()
            case (_, 0, .some): try layout(of: member.type, within: open)
            case (_, 0, nil): try number(member)
            default: unsafe RecordLayout(.address, width: MemoryLayout<UnsafeRawPointer>.size)
            }
        return zip(member.dimensions ?? [], member.strides ?? []).reversed().reduce(element) { inner, extent in RecordLayout(repeating: inner, count: extent.0, stride: extent.1) }
    }

    private func rows(in list: Record, within open: Set<String>) throws(RenderingError) -> RecordLayout.Rows {
        func member(_ name: String) throws(RenderingError) -> Member {
            try RenderingError.require(list.fields.first { member in member.name == name }, or: .refused(.init(.absent, at: name, stating: "A list of rows needs its \(name)")))
        }
        let first = try member("first")
        return .init(
            first: first.offset, count: try member("count").offset, offset: try member("offset").offset,
            row: try layout(of: first.type, within: open).described(by: records[first.type]?.parameters ?? []))
    }

    private func number(_ member: Member) throws(RenderingError) -> RecordLayout {
        let name = member.scalar ?? "opaque"
        let lanes = member.lanes ?? 1
        let whole = member.dimensions?.reduce(member.size) { size, count in size / max(count, 1) } ?? member.size
        let width = Int(name.drop { letter in !letter.isNumber }).map { bits in bits / UInt8.bitWidth } ?? whole / lanes
        let highest = Int128(1) << (UInt8.bitWidth * width)
        let scalar: RecordLayout.Scalar =
            switch (member.role, name.prefix { letter in !letter.isNumber }) {
            case (.gpu?, _): .allocation
            case (_, "float"): .real
            case (_, "bool"): .integer(0...1)
            case (_, "int"): .integer(-(highest / 2)...(highest / 2 - 1))
            case (_, "uint"): .integer(0...(highest - 1))
            default: .opaque
            }
        try RenderingError.require(width * lanes <= whole, .unfit, at: member.name, stating: "\(lanes) lanes of \(name) exceed the \(whole) bytes of \(member.name)")
        return RecordLayout(scalar, width: width, count: lanes, size: whole, alignment: member.alignment)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASUREMENTS]

extension RecordLayout {
    public init<Element: BitwiseCopyable>(of type: Element.Type) { self.init(measuring: type) }

    init<Element>(measuring type: Element.Type) {
        func whole<Number: FixedWidthInteger>(_: Number.Type) -> Self { Self(.whole(Number.self), width: MemoryLayout<Number>.size) }
        func choice<Choice: NativeChoice>(_: Choice.Type) -> Self { whole(Choice.RawValue.self) }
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
            case let type as any FixedWidthInteger.Type: whole(type)
            case is any BinaryFloatingPoint.Type: Self(.real, width: MemoryLayout<Element>.size)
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
