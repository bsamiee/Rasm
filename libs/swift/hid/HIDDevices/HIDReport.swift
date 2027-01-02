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
        public enum Role: Sendable {
            case response
            case error
        }

        let role: Role
        let id: HIDReportID?
        let length: Int
        private let offset: Int
        private let bytes: Data
        private let mask: Data

        private var positions: Range<Int> { offset..<(offset + mask.count) }

        var isFramed: Bool { !mask.isEmpty && id.map { HIDReportID.allReports.contains($0) && (offset > 0 || matches($0.rawValue, at: 0)) } != false }

        public init(_ role: Role, id: HIDReportID?, length: Int, offset: Int, bytes: Data, mask: Data) {
            let fits = bytes.count == mask.count && offset >= 0 && offset <= length && bytes.count <= length - offset
            let bits = fits ? mask.trimming { $0 == 0 } : Data()
            let skip = bits.isEmpty ? 0 : bits.startIndex - mask.startIndex
            let values = Data(zip(bytes.dropFirst(skip), bits).lazy.map { value, mask in value & mask })
            (self.role, self.id, self.length, self.offset) = (role, id, length, fits ? offset + skip : 0)
            (self.bytes, self.mask) = (values, bits.subdata(in: bits.indices))
        }

        init(_ role: Role = .response, fields: [UInt8?] = [], id: HIDReportID? = nil, length: Int, offset: Int = 0) {
            self.init(role, id: id, length: length, offset: offset, bytes: Data(fields.lazy.map { $0 ?? 0 }), mask: Data(fields.lazy.map { $0 == nil ? 0 : UInt8.max }))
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

    public init(type: HIDReportType, id: HIDReportID?, payload: Data) { self.init(type, id: id, length: 0, payload: payload) }

    public init(type: HIDReportType, id: HIDReportID?, wireBytes: Data) throws(DeviceError) {
        (self.type, self.id, self.wireBytes) = (type, id, wireBytes)
        try requireFraming()
    }

    init(_ type: HIDReportType, id: HIDReportID?, length: Int, payload: some Collection<UInt8> & ContiguousBytes) {
        (self.type, self.id) = (type, id)
        var bytes = id.map { Data([$0.rawValue]) } ?? Data()
        let count = max(length, bytes.count + payload.count)
        bytes.reserveCapacity(count)
        bytes.append(contentsOf: payload)
        bytes.count = count
        wireBytes = bytes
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
        (0..<count).firstIndex(of: position).flatMap { position in
            let start = offset + position * size
            let (first, skip) = start.quotientAndRemainder(dividingBy: UInt8.bitWidth)
            let (last, bit) = (start + size - 1).quotientAndRemainder(dividingBy: UInt8.bitWidth)
            return bytes.loadUnaligned(fromByteOffset: last, as: UInt8.self).flatMap { byte in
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
            }
        }
    }
}

extension Collection<UInt8> {
    func padded(to count: Int) -> [UInt8] {
        let length = self.count
        return count > length ? Array(chain(self, repeatElement(0, count: count - length))) : Array(self)
    }
}
