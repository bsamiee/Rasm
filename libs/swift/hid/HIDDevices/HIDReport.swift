private import Algorithms
public import CoreHID
private import Encoding
public import Foundation
internal import IOKit.hid

// --- [TYPES] ---------------------------------------------------------------------------

public struct HIDReport: Codable, Hashable, Sendable {
    private struct Frame: Codable, Sendable {
        let type: IOHIDReportType.RawValue
        let id: UInt8?
        let wireBytes: Data
    }

    public struct Reply: Hashable, Sendable {
        let id: HIDReportID?
        let length: Int
        private let offset: Int
        private let bytes: Data
        private let mask: Data
        let isRefusal: Bool

        private var positions: Range<Int> { offset..<(offset + mask.count) }

        var isFramed: Bool { !mask.isEmpty && id.map { HIDReportID.allReports.contains($0) && (offset > 0 || matches($0.rawValue, at: 0)) } != false }

        public static func answer(id: HIDReportID?, length: Int, offset: Int, bytes: Data, mask: Data) -> Self {
            pattern(id: id, length: length, offset: offset, bytes: bytes, mask: mask, isRefusal: false)
        }

        public static func refusal(id: HIDReportID?, length: Int, offset: Int, bytes: Data, mask: Data) -> Self {
            pattern(id: id, length: length, offset: offset, bytes: bytes, mask: mask, isRefusal: true)
        }

        private static func pattern(id: HIDReportID?, length: Int, offset: Int, bytes: Data, mask: Data, isRefusal: Bool) -> Self {
            let fits = bytes.count == mask.count && offset >= 0 && offset <= length && bytes.count <= length - offset
            let bits = fits ? mask.trimming { $0 == 0 } : Data()
            let skip = bits.isEmpty ? 0 : bits.startIndex - mask.startIndex
            let values = Data(zip(bytes.dropFirst(skip), bits).lazy.map { value, mask in value & mask })
            return Self(id: id, length: length, offset: fits ? offset + skip : 0, bytes: values, mask: bits.subdata(in: bits.indices), isRefusal: isRefusal)
        }

        static func fields(_ fields: [UInt8?] = [], id: UInt8? = nil, length: Int, offset: Int = 0, isRefusal: Bool = false) -> Self {
            let bits = fields.trimming { $0 == nil }
            return Self(
                id: id.flatMap(HIDReportID.init(rawValue:)), length: length, offset: offset + bits.startIndex, bytes: Data(bits.lazy.map { $0 ?? 0 }),
                mask: Data(bits.lazy.map { $0 == nil ? 0 : UInt8.max }), isRefusal: isRefusal)
        }

        func matches(_ report: HIDReport, prefix: Int = .max) -> Bool {
            report.id == id && report.wireBytes.count == length && positions.upperBound <= length && positions.clamped(to: 0..<prefix).allSatisfy { matches(report[$0], at: $0) }
        }

        func intersects(_ other: Self) -> Bool {
            id == other.id && length == other.length
                && positions.clamped(to: other.positions).allSatisfy { position in
                    let index = position - other.offset
                    return matches(other.bytes.bytes[index], at: position, mask: other.mask.bytes[index])
                }
        }

        private func matches(_ byte: UInt8, at position: Int, mask other: UInt8 = .max) -> Bool {
            let index = position - offset
            return (bytes.bytes[index] ^ byte) & mask.bytes[index] & other == 0
        }
    }

    public let type: HIDReportType
    public let id: HIDReportID?
    public let wireBytes: Data

    public init(type: HIDReportType, id: HIDReportID?, payload: Data) { self.init(type, id: id, payload: payload, length: 0) }

    public init(type: HIDReportType, id: HIDReportID?, wireBytes: Data) throws(DeviceError) {
        (self.type, self.id, self.wireBytes) = (type, id, wireBytes)
        try requireFraming()
    }

    init(_ type: HIDReportType, id: UInt8?, length: Int, payload: [UInt8]) { self.init(type, id: id.flatMap(HIDReportID.init(rawValue:)), payload: payload, length: length) }

    private init(_ type: HIDReportType, id: HIDReportID?, payload: some Collection<UInt8> & ContiguousBytes, length: Int) {
        (self.type, self.id) = (type, id)
        switch id {
        case nil where length <= payload.count: wireBytes = Data(payload)
        default:
            var bytes = id.map { Data(repeating: $0.rawValue, count: 1) } ?? Data()
            let count = max(length, bytes.count + payload.count)
            bytes.reserveCapacity(count)
            bytes.append(contentsOf: payload)
            bytes.count = count
            wireBytes = bytes
        }
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let frame = try Frame(from: decoder)
        let type = try DeviceError.require(HIDReportType.ioKit.first { $0.value.rawValue == frame.type }?.key, or: .unsupportedReport)
        let id = try frame.id.map { raw throws(DeviceError) in try DeviceError.require(HIDReportID(rawValue: raw), or: .malformed(frame.wireBytes, offset: 0)) }
        try self.init(type: type, id: id, wireBytes: frame.wireBytes)
    }

    public var payload: Data { wireBytes.dropFirst(payloadOffset) }
    fileprivate var payloadOffset: Int { id == nil ? 0 : MemoryLayout<HIDReportID.RawValue>.size }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try requireFraming()
        let code = try DeviceError.require(HIDReportType.ioKit[type], or: .unsupportedReport)
        try Frame(type: code.rawValue, id: id?.rawValue, wireBytes: wireBytes).encode(to: encoder)
    }

    private func requireFraming() throws(DeviceError) {
        try DeviceError.require(id.map { HIDReportID.allReports.contains($0) && wireBytes.first == $0.rawValue } != false, .malformed(wireBytes, offset: 0))
    }

    subscript(offset: Int) -> UInt8 { wireBytes.bytes[offset] }
    subscript(ifPresent offset: Int) -> UInt8? { wireBytes.bytes.loadUnaligned(fromByteOffset: offset, as: UInt8.self) }

    func word(at offset: Int, _ order: ByteOrder = .bigEndian) -> UInt16 { wireBytes.bytes.load(fromByteOffset: offset, as: UInt16.self, order) }
    func bytes(_ range: Range<Int>) -> Data { Data(wireBytes.dropFirst(range.lowerBound).prefix(range.count)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDReportType {
    fileprivate static let ioKit: [Self: IOHIDReportType] = [.input: kIOHIDReportTypeInput, .output: kIOHIDReportTypeOutput, .feature: kIOHIDReportTypeFeature]

    var controlType: IOHIDReportType? { self == .input ? nil : Self.ioKit[self] }
}

extension HIDConnection.Descriptor.Field {
    public func value(at position: Int, in report: HIDReport) -> Int64? {
        type == report.type && reportID == report.id ? value(at: position, in: report.wireBytes.bytes.extracting(droppingFirst: report.payloadOffset), offset: offset) : nil
    }

    public func value(at position: Int, in bytes: borrowing RawSpan) -> Int64? { value(at: position, in: bytes, offset: 0) }

    private func value(at position: Int, in bytes: borrowing RawSpan, offset: Int) -> Int64? {
        switch position {
        case 0..<count:
            let start = offset + position * size
            let (first, skip) = start.quotientAndRemainder(dividingBy: UInt8.bitWidth)
            let (last, bit) = (start + size - 1).quotientAndRemainder(dividingBy: UInt8.bitWidth)
            switch bytes.loadUnaligned(fromByteOffset: last, as: UInt8.self) {
            case let byte?:
                let padding = UInt8.bitWidth - bit - 1
                let top = byte << padding
                let high = ((logicalMinimum ?? 0) < 0 ? Int64(Int8(bitPattern: top)) : Int64(top)) >> padding
                return first == last
                    ? high >> skip
                    : (first..<last).reversed().reduce(Optional(high)) { value, index in
                        let drop = index == first ? skip : 0
                        let width = UInt8.bitWidth - drop
                        let low = Int64(bytes[index] >> drop)
                        return value.flatMap { upper in
                            let combined = upper << width | low
                            return combined >> width == upper ? combined : nil
                        }
                    }
            case nil: return nil
            }
        default: return nil
        }
    }
}

extension Collection<UInt8> {
    func padded(to count: Int) -> [UInt8] {
        let length = self.count
        return count > length ? Array(chain(self, repeatElement(0, count: count - length))) : Array(self)
    }
}

extension UInt16 {
    var bytesBE: [UInt8] { [UInt8(truncatingIfNeeded: self >> UInt8.bitWidth), UInt8(truncatingIfNeeded: self)] }
    var bytesLE: [UInt8] { byteSwapped.bytesBE }
}
