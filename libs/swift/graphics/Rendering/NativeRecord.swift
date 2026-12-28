internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeRecord: ListedRecord, Codable, Editable, Equatable { init() }

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension NativeRecord { public static var listing: String { "[]" } }

extension NativeRecord where Self: BitwiseCopyable {
    private var bytes: Data { withUnsafeBytes(of: self) { bytes in unsafe Data(bytes) } }

    public static func == (left: Self, right: Self) -> Bool {
        let (one, other) = (left.bytes, right.bytes)
        return one == other || layout.fields.allSatisfy { field in one[field.place] == other[field.place] }
    }

    public var version: UInt64 {
        var hasher = Hasher()
        withUnsafeBytes(of: self) { bytes in unsafe hasher.combine(bytes: bytes) }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    // --- [DESIGNS]

    public init(from decoder: any Decoder) throws(any Error) {
        self.init()
        let name = String(describing: Self.self)
        let read = try Self.layout.read(JSONValue(from: decoder), as: name, by: DesignParts.of(decoder.userInfo))
        try RenderingError.require(read.members.isEmpty, .unfit, at: name, stating: "\(name) stands alone here, so none of its numbers can follow a field")
        withUnsafeMutableBytes(of: &self) { record in unsafe record.copyBytes(from: read.bytes.prefix(record.count)) }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try Self.layout.stated(bytes, of: String(describing: Self.self), by: DesignParts.of(encoder.userInfo)).encode(to: encoder)
    }
}
