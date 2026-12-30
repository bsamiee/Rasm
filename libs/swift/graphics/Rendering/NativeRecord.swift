public import Containers
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeRecord: ListedRecord, Codable, Editable, Equatable { init() }

extension NativeRecord {
    public static var listing: String { "[]" }

    private var bytes: Data { withUnsafeBytes(of: self) { bytes in unsafe Data(bytes) } }

    private static var regions: some Sequence<Range<Int>> {
        let layout = Self.layout
        let size = MemoryLayout<Self>.size
        let occupied = layout.occupied.isEmpty ? RangeSet(0..<min(size, layout.stride)) : layout.occupied
        return stride(from: 0, to: size, by: layout.stride).lazy.flatMap { start in occupied.ranges.lazy.map { range in (start + range.lowerBound)..<(start + range.upperBound) } }
    }

    public static func == (left: Self, right: Self) -> Bool {
        withUnsafeBytes(of: left) { one in withUnsafeBytes(of: right) { other in regions.allSatisfy { range in unsafe one[range].elementsEqual(other[range]) } } }
    }

    public func hash(into hasher: inout Hasher) {
        withUnsafeBytes(of: self) { bytes in Self.regions.forEach { range in unsafe hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: bytes[range])) } }
    }

    public var version: UInt64 {
        var hasher = Hasher()
        hash(into: &hasher)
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

    public func encode(to encoder: any Encoder) throws(any Error) { try Self.layout.stated(bytes, of: String(describing: Self.self), by: DesignParts.of(encoder.userInfo)).encode(to: encoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }
