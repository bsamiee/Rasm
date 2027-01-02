public import Encoding
public import Foundation
private import IOBluetooth

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothPeripheral {
    public struct Proximity: Hashable, Sendable {
        public struct Placement: Hashable, Sendable {
            fileprivate let status: UInt8

            public var transmittingSide: AudioDevice.EarPlacement.Side { status & 0x20 == 0 ? .right : .left }
            public var isWorn: Bool { isInEar(.left) || isInEar(.right) }
            public var areBothInCase: Bool { reportsBoth && !isWorn }
            public var hasEarbudInCase: Bool { reportsLid || status & 0x10 != 0 }
            public var singleEarbudInCase: AudioDevice.EarPlacement.Side? {
                let side = firstEar.opposite
                return hasEarbudInCase && !reportsBoth && !isInEar(side) ? side : nil
            }

            public func isInEar(_ side: AudioDevice.EarPlacement.Side) -> Bool { status & (side == firstEar ? 0x02 : 0x08) != 0 }

            private var reportsBoth: Bool { status & 0x04 != 0 }
            private var transmittingEarbudInCase: Bool { status & 0x40 != 0 }
            private var firstEar: AudioDevice.EarPlacement.Side { transmittingEarbudInCase ? transmittingSide.opposite : transmittingSide }
            fileprivate var reportsLid: Bool { reportsBoth || transmittingEarbudInCase }
        }

        public enum Color: UInt8, Sendable {
            case white = 0
            case black = 1
            case red = 2
            case blue = 3
            case pink = 4
            case gray = 5
            case silver = 6
            case gold = 7
            case roseGold = 8
            case spaceGray = 9
            case darkBlue = 10
            case lightBlue = 11
            case yellow = 12
        }

        public enum ConnectionState: UInt8, Sendable {
            case disconnected = 0
            case idle = 4
            case music = 5
            case call = 6
            case ringing = 7
            case hangingUp = 9
        }

        public static let vendorID = UInt16(kBluetoothCompanyIdentiferApple.rawValue)

        public let productID: UInt16
        public let placement: Placement
        public let batteries: [BatteryLevel]
        public let color: OpenEnum<Color>
        public let connectionState: OpenEnum<ConnectionState>
        public let isLidClosed: Bool?

        static func productID(in manufacturerData: Data) -> UInt16? {
            let bytes = manufacturerData.bytes
            let payloadLength = 0x19
            let message = bytes.byteCount == 4 + payloadLength && bytes.load(fromByteOffset: 0, as: UInt16.self, .littleEndian) == vendorID
            return message && bytes[2] == 0x07 && Int(bytes[3]) == payloadLength && bytes[4] == 0x01 ? bytes.load(fromByteOffset: 5, as: UInt16.self, .littleEndian) : nil
        }

        public init?(manufacturerData: Data) {
            switch Self.productID(in: manufacturerData) {
            case let product?:
                let bytes = manufacturerData.bytes
                productID = product
                let placement = Placement(status: bytes[7] & 0x7E)
                self.placement = placement
                let flags = bytes[9]
                let transmitted = (charge: bytes[8] & 0x0F, mask: UInt8(0x10))
                let other = (charge: bytes[8] >> 4, mask: UInt8(0x20))
                let (left, right) = placement.transmittingSide == .left ? (transmitted, other) : (other, transmitted)
                let parts: [(BatteryLevel.Part, (charge: UInt8, mask: UInt8))] = [(.left, left), (.right, right), (.chargingCase, (flags & 0x0F, 0x40))]
                batteries = parts.compactMap { part, field in BatteryLevel(part: part, level: Double(field.charge), maximum: 10, isCharging: flags & field.mask != 0) }
                isLidClosed = placement.reportsLid ? bytes[10] & 0x08 != 0 : nil
                color = OpenEnum(rawValue: bytes[11])
                connectionState = OpenEnum(rawValue: bytes[12])
            case nil: return nil
            }
        }
    }
}
