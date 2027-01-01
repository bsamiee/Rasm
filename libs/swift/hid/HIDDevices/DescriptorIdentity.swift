public import CoreHID
public import Foundation
private import IOKit.hid

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection.Descriptor {
    public struct Identity: Codable, Hashable, Sendable {
        private struct Usage: Codable, Hashable, Sendable {
            let page: UInt16
            let usage: UInt16?

            init(_ value: HIDUsage) { (page, usage) = (value.page, value.usage) }

            var value: HIDUsage { HIDUsage(page: page, usage: usage) }
        }

        public let vendorID: UInt32?
        public let vendorIDSource: UInt32?
        public let productID: UInt32?
        public let versionNumber: UInt64?
        public let product: String?
        public let manufacturer: String?
        public let modelNumber: String?
        public let serialNumber: String?
        public let uniqueID: String?
        public let physicalDeviceUniqueID: String?
        public let hidRMHash: Data?
        public let isBuiltIn: Bool?
        public let isVirtual: Bool?
        public let locationID: UInt64?
        public let usbInterfaceNumber: UInt8?
        private let transportName: String?
        private let primary: Usage?
        private let reported: [Usage]

        fileprivate init(_ descriptor: HIDConnection.Descriptor) {
            (vendorID, vendorIDSource, productID, versionNumber) = (descriptor.vendorID, descriptor.vendorIDSource, descriptor.productID, descriptor.versionNumber)
            (product, manufacturer, modelNumber) = (descriptor.product, descriptor.manufacturer, descriptor.modelNumber)
            (serialNumber, uniqueID, physicalDeviceUniqueID, hidRMHash) = (descriptor.serialNumber, descriptor.uniqueID, descriptor.physicalDeviceUniqueID, descriptor.hidRMHash)
            (isBuiltIn, isVirtual, locationID, usbInterfaceNumber) = (descriptor.isBuiltIn, descriptor.isVirtual, descriptor.locationID, descriptor.usbInterfaceNumber)
            transportName = descriptor.transport?.property
            primary = descriptor.primaryUsage.map(Usage.init)
            reported = descriptor.usages.map(Usage.init)
        }

        public var transport: HIDDeviceTransport? { transportName.map(HIDDeviceTransport.init(property:)) }
        public var primaryUsage: HIDUsage? { primary?.value }
        public var usages: [HIDUsage] { reported.map(\.value) }
    }

    public var identity: Identity { Identity(self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDDeviceTransport {
    private static let properties: [String: Self] = [
        kIOHIDTransportUSBValue: .usb, kIOHIDTransportBluetoothValue: .bluetooth, kIOHIDTransportBluetoothLowEnergyValue: .bluetoothLowEnergy, kIOHIDTransportBTAACPValue: .bluetoothAACP,
        kIOHIDTransportAIDBValue: .aid, kIOHIDTransportI2CValue: .i2c, kIOHIDTransportSPIValue: .spi, kIOHIDTransportSerialValue: .serial, kIOHIDTransportIAPValue: .iap,
        kIOHIDTransportAirPlayValue: .airPlay, kIOHIDTransportSPUValue: .spu, kIOHIDTransportFIFOValue: .fifo, kIOHIDTransportInductiveInBandValue: .inductiveInBand,
        kIOHIDTransportVirtualValue: .virtual
    ]

    init(property: String) { self = property == "Bluetooth Low Energy" ? .bluetoothLowEnergy : Self.properties[property] ?? .unknown(property) }

    var normalized: Self { if case .unknown(let name) = self { Self(property: name) } else { self } }

    fileprivate var property: String? {
        switch self {
        case .unknown(let name): name
        default: Self.properties.first { $0.value == self }?.key
        }
    }
}
