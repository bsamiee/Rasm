public import Containers
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeRecord: ListedRecord, Codable, Editable, Equatable { init() }

extension NativeRecord {
    public static func == (left: Self, right: Self) -> Bool { layout.equates(left, right) }

    public func hash(into hasher: inout Hasher) {
        withUnsafeBytes(of: self) { bytes in unsafe Self.layout.identity(of: bytes).forEach { range in unsafe hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: bytes[range])) } }
    }

    public var version: UInt64 {
        var hasher = Hasher()
        hash(into: &hasher)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    // --- [DESIGNS]

    public init(from decoder: any Decoder) throws(any Error) {
        self.init()
        let (name, base) = (String(describing: Self.self), withUnsafeBytes(of: self) { record in unsafe Data(record) })
        let read = try Self.layout.read(JSONValue(from: decoder), as: name, by: DesignParts.of(decoder.userInfo), starting: base)
        try RenderingError.require(read.members.isEmpty, .unfit, at: name, stating: "\(name) stands alone here, so none of its numbers can follow a field")
        withUnsafeMutableBytes(of: &self) { record in Self.layout.occupied.forEach { range in unsafe record[range].copyBytes(from: read.bytes[range]) } }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let bytes = withUnsafeBytes(of: self) { record in unsafe Data(record) }
        try Self.layout.stated(bytes, of: String(describing: Self.self), by: DesignParts.of(encoder.userInfo)).encode(to: encoder)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { RecordLayout(of: Value.self).equates(left, right) }

extension RecordLayout {
    fileprivate func equates<Record>(_ left: Record, _ right: Record) -> Bool {
        refusal == nil && withUnsafeBytes(of: left) { one in withUnsafeBytes(of: right) { other in unsafe identity(of: one).allSatisfy { range in unsafe one[range].elementsEqual(other[range]) } } }
    }
}
