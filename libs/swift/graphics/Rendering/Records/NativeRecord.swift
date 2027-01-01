public import Containers
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeRecord: ListedRecord, Codable, Editable, Equatable { init() }

extension NativeRecord {
    public init(from decoder: any Decoder) throws(any Error) {
        self.init()
        let path = DesignParts.path(for: decoder.codingPath)
        let name = path.isEmpty ? String(describing: Self.self) : path
        let base = withUnsafeBytes(of: self) { record in unsafe Data(record) }
        let read = try Self.layout.read(JSONValue(from: decoder), as: name, by: DesignParts.of(decoder.userInfo), starting: base)
        try RenderingError.require(none: read.refusals)
        try RenderingError.require(read.members.isEmpty, .unfit, at: name, stating: "\(name) stands alone here, so none of its numbers can follow a field")
        withUnsafeMutableBytes(of: &self) { record in Self.layout.identity(of: read.bytes.bytes).forEach { range in unsafe record[range].copyBytes(from: read.bytes[range]) } }
    }

    public var version: UInt64 {
        var hasher = Hasher()
        hash(into: &hasher)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    public static func == (left: Self, right: Self) -> Bool { layout.equates(left, right) }

    public func hash(into hasher: inout Hasher) {
        let bytes = unsafe Span(ofOne: self).bytes
        Self.layout.identity(of: bytes).forEach { range in hasher.combine(bytes: bytes.extracting(range)) }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let bytes = withUnsafeBytes(of: self) { record in unsafe Data(record) }
        let path = DesignParts.path(for: encoder.codingPath)
        try Self.layout.stated(bytes, of: path.isEmpty ? String(describing: Self.self) : path, by: DesignParts.of(encoder.userInfo)).encode(to: encoder)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { RecordLayout(of: Value.self).equates(left, right) }

extension RecordLayout {
    fileprivate func equates<Record>(_ left: Record, _ right: Record) -> Bool {
        refusal == nil
            && withUnsafeBytes(of: left) { one in withUnsafeBytes(of: right) { other in unsafe identity(of: one.bytes).allSatisfy { range in unsafe one[range].elementsEqual(other[range]) } } }
    }
}
