public import Encoding
public import Foundation
private import IOBluetooth
private import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothPeripheral {
    public struct Proximity: Hashable, Sendable {
        public struct Level: Hashable, Sendable {
            public static let resolution: UInt8 = 10

            public let percentage: UInt8
            public let isCharging: Bool
        }

        public struct Placement: Hashable, Sendable {
            fileprivate let status: UInt8

            public var sender: AudioDevice.EarPlacement.Side { status & 0x20 == 0 ? .right : .left }
            public var isWorn: Bool { isInEar(.left) || isInEar(.right) }
            public var areBothInCase: Bool { reportsBoth && !isWorn }
            public var hasPodInCase: Bool { reportsLid || status & 0x10 != 0 }
            public var singlePodInCase: AudioDevice.EarPlacement.Side? {
                let side = firstEar.opposite
                return hasPodInCase && !reportsBoth && !isInEar(side) ? side : nil
            }

            public func isInEar(_ side: AudioDevice.EarPlacement.Side) -> Bool { status & (side == firstEar ? 0x02 : 0x08) != 0 }

            private var reportsBoth: Bool { status & 0x04 != 0 }
            private var reportsSenderInCase: Bool { status & 0x40 != 0 }
            private var firstEar: AudioDevice.EarPlacement.Side { reportsSenderInCase ? sender.opposite : sender }
            fileprivate var reportsLid: Bool { reportsBoth || reportsSenderInCase }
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

        public let productID: UInt16
        public let placement: Placement
        public let left: Level?
        public let right: Level?
        public let enclosure: Level?
        public let color: OpenEnum<Color>
        public let connectionState: OpenEnum<ConnectionState>
        public let isLidClosed: Bool?

        public var localizedModelName: String? {
            let tag = "\(kBluetoothCompanyIdentiferApple.rawValue):\(productID)"
            return UTType(tag: tag, tagClass: UTTagClass(rawValue: "public.bluetooth-vendor-product-id"), conformingTo: nil)?.localizedDescription
        }

        public init?(manufacturerData: Data) {
            let bytes = manufacturerData.bytes
            let payloadLength = 0x19
            switch bytes.byteCount {
            case 4 + payloadLength
            where bytes.load(fromByteOffset: 0, as: UInt16.self, .littleEndian) == kBluetoothCompanyIdentiferApple.rawValue && bytes[2] == 0x07 && Int(bytes[3]) == payloadLength && bytes[4] == 0x01:
                productID = bytes.load(fromByteOffset: 5, as: UInt16.self, .littleEndian)
                placement = Placement(status: bytes[7] & 0x7E)
                let (batteries, flags) = (bytes[8], bytes[9])
                func level(_ nibble: UInt8, chargingMask: UInt8) -> Level? { nibble < 0x0F ? Level(percentage: min(nibble * Level.resolution, 100), isCharging: flags & chargingMask != 0) : nil }
                let sender = level(batteries & 0x0F, chargingMask: 0x10)
                let other = level(batteries >> 4, chargingMask: 0x20)
                (left, right) = placement.sender == .left ? (sender, other) : (other, sender)
                enclosure = level(flags & 0x0F, chargingMask: 0x40)
                isLidClosed = placement.reportsLid ? bytes[10] & 0x08 != 0 : nil
                color = OpenEnum(rawValue: bytes[11])
                connectionState = OpenEnum(rawValue: bytes[12])
            default: return nil
            }
        }
    }
}
