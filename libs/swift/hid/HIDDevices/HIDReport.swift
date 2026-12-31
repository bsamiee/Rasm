public import CoreHID
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct HIDReport: Equatable, Sendable {
    public struct Reply: Hashable, Sendable {
        let id: HIDReportID?
        let length: Int
        let offset: Int
        let bytes: Data
        let mask: Data
        let isRefusal: Bool

        var isFramed: Bool {
            let isBounded = bytes.count == mask.count && bytes.count <= length && (0...(length - bytes.count)).contains(offset) && mask.contains { $0 != 0 }
            let agreesWithID = offset > 0 || id.map { ($0.rawValue ^ (bytes.first ?? 0)) & (mask.first ?? 0) == 0 } != false
            return isBounded && agreesWithID && id?.rawValue != 0
        }

        public static func answer(id: HIDReportID?, length: Int, offset: Int, bytes: Data, mask: Data) -> Self {
            Self(id: id, length: length, offset: offset, bytes: Data(bytes), mask: Data(mask), isRefusal: false)
        }

        public static func refusal(id: HIDReportID?, length: Int, offset: Int, bytes: Data, mask: Data) -> Self {
            Self(id: id, length: length, offset: offset, bytes: Data(bytes), mask: Data(mask), isRefusal: true)
        }

        static func fields(_ fields: [UInt8?] = [], id: UInt8? = nil, length: Int, offset: Int = 0, isRefusal: Bool = false) -> Self {
            let (bytes, mask) = (fields.map { $0 ?? 0 }, fields.map { field -> UInt8 in field == nil ? 0 : 0xFF })
            return Self(id: id.flatMap(HIDReportID.init(rawValue:)), length: length, offset: offset, bytes: Data(bytes), mask: Data(mask), isRefusal: isRefusal)
        }

        func matches(_ report: HIDReport) -> Bool {
            report.id == id && report.wireBytes.count == length && zip(report.wireBytes.dropFirst(offset), zip(bytes, mask)).allSatisfy { input, expected in (input ^ expected.0) & expected.1 == 0 }
        }

        func intersects(_ other: Self) -> Bool {
            id == other.id && length == other.length
                && (0..<length).allSatisfy { position in
                    let (mine, theirs) = (significant(at: position), other.significant(at: position))
                    return (mine.byte ^ theirs.byte) & mine.mask & theirs.mask == 0
                }
        }

        private func significant(at position: Int) -> (byte: UInt8, mask: UInt8) {
            let index = position - offset
            return bytes.indices.contains(index) ? (bytes[index], mask[index]) : (0, 0)
        }
    }

    public let type: HIDReportType
    public let id: HIDReportID?
    public let wireBytes: Data
    public var payload: Data { id == nil ? wireBytes : wireBytes.dropFirst() }

    public init(type: HIDReportType, id: HIDReportID?, payload: Data) {
        (self.type, self.id) = (type, id)
        wireBytes = Data([id?.rawValue].compactMap(\.self)) + payload
    }

    public init(type: HIDReportType, id: HIDReportID?, wireBytes: Data) throws(DeviceError) {
        try DeviceError.require(id == nil || id?.rawValue == wireBytes.first && id?.rawValue != 0, .malformed(wireBytes, offset: 0))
        (self.type, self.id, self.wireBytes) = (type, id, wireBytes)
    }

    init(_ type: HIDReportType, id: UInt8?, length: Int, payload: [UInt8]) {
        self.init(type: type, id: id.flatMap(HIDReportID.init(rawValue:)), payload: Data(payload.padded(to: length - (id == nil ? 0 : 1))))
    }

    // --- [FIELDS]

    subscript(offset: Int) -> UInt8 { wireBytes.bytes.load(fromByteOffset: offset, as: UInt8.self) }

    subscript(ifPresent offset: Int) -> UInt8? { offset < wireBytes.count ? self[offset] : nil }

    func word(at offset: Int, _ order: ByteOrder = .bigEndian) -> UInt16 { wireBytes.bytes.load(fromByteOffset: offset, as: UInt16.self, order) }

    func bytes(_ range: Range<Int>) -> Data { Data(wireBytes.dropFirst(range.lowerBound).prefix(range.count)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<UInt8> { func padded(to count: Int) -> [UInt8] { Array(self) + Array(repeating: 0, count: Swift.max(0, count - self.count)) } }

extension UInt16 {
    var bytesBE: [UInt8] { [UInt8(truncatingIfNeeded: self >> 8), UInt8(truncatingIfNeeded: self)] }
    var bytesLE: [UInt8] { bytesBE.reversed() }
}
