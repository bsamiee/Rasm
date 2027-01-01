private import Encoding
public import Foundation
private import IOBluetooth

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothDevice {
    public struct Address: Hashable, Codable, Sendable {
        private static let byteCount = MemoryLayout<BluetoothDeviceAddress>.size

        public let bytes: Data

        public init?(_ text: String) {
            let separator: Character = text.contains(":") ? ":" : "-"
            let octets = text.split(separator: separator, maxSplits: Self.byteCount, omittingEmptySubsequences: false)
            let grouped = octets.count == Self.byteCount && octets.allSatisfy { $0.utf8.count == 2 }
            do { try self.init(bytes: Data(hexEncoded: grouped ? String(octets.joined()) : text), codingPath: []) } catch { return nil }
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let container = try decoder.singleValueContainer()
            try self.init(bytes: container.decode(Data.self), codingPath: container.codingPath)
        }

        private init(bytes: Data, codingPath: [any CodingKey]) throws(DecodingError) {
            try DecodingError.require(
                bytes.count == Self.byteCount && bytes.contains { $0 != .min } && bytes.contains { $0 != .max },
                .dataCorrupted(.init(codingPath: codingPath, debugDescription: "Expected a usable \(Self.byteCount)-byte Bluetooth address")))
            self.bytes = bytes
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.singleValueContainer()
            try container.encode(bytes)
        }
    }

    public var address: Address? { Address(id) }
}
