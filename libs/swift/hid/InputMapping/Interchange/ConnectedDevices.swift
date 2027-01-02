internal import Algorithms
internal import CoreHID
public import Encoding
public import HIDDevices
internal import Host
internal import OrderedCollections

// --- [REPORT] --------------------------------------------------------------------------

extension MappingCommand {
    public static func connectedDevices<ID: Codable & Hashable & Sendable>(
        _ devices: [DeviceInventory<ID>.Entry], identifiers: Set<MappingDocument.Global.Identity> = [], controls: (ID) -> Set<UInt16> = { _ in [] }
    ) -> JSONValue {
        let connected = devices.filter { device in device.isConnected }
        let listed: [Interface] = connected.flatMap { device -> [Interface] in
            let buttons = controls(device.id)
            return device.interfaces.values.map { interface in Interface(id: interface.registryID, identity: interface.descriptor.identity, selected: identifiers, controls: buttons) }
        }
        let rows: [Interface] = listed.sorted { first, second in first.id < second.id }
        let groups: OrderedDictionary<JSONValue, [Interface]> = OrderedDictionary(grouping: rows) { row in row.identifiers }
        return .array(groups.values.compactMap { interfaces in interfaces.first.map { first in first.report(interfaces) } })
    }

    private struct Interface {
        let id: UInt64
        let identity: HIDConnection.Descriptor.Identity
        let controls: Set<UInt16>
        let traits: Set<DevicePattern.Trait>
        let identifiers: JSONValue
        let details: JSONValue

        init(id: UInt64, identity: HIDConnection.Descriptor.Identity, selected: Set<MappingDocument.Global.Identity>, controls: Set<UInt16>) {
            self.id = id
            self.identity = identity
            self.controls = controls
            let traits = RuleContext.Device(interfaces: [identity]).traits
            self.traits = traits
            let address = identity.identities.compactMap { key -> String? in
                switch key {
                case .address(let address): address.spelling
                default: nil
                }
            }.min()
            var product: [MappingField: JSONValue] = [:]
            product[.vendorID] = identity.vendorID.flatMap(Self.number)
            product[.productID] = identity.productID.flatMap(Self.number)
            var extra: [MappingDocument.Global.Identity: JSONValue] = [:]
            extra[.location] = identity.locationID.flatMap(Self.number)
            extra[.serial] = identity.serialNumber.flatMap(Self.text)
            extra[.transport] = (identity.transport?.platformName).flatMap(Self.text)
            extra[.address] = address.map(JSONValue.string)
            func properties(_ keys: Set<MappingDocument.Global.Identity>) -> [MappingField: JSONValue] {
                Dictionary(uniqueKeysWithValues: extra.filter { keys.contains($0.key) }.map { ($0.key.field, $0.value) })
            }
            details = .mapping(product.merging(properties(Set(extra.keys))) { _, new in new })
            let fields = product.isEmpty ? selected.union([.address]) : selected
            product.merge(properties(fields)) { _, new in new }
            let kinds = traits.subtracting([.touchBar, .builtInKeyboard])
            product.merge(MappingValue.traits.compactMapValues { kinds.contains($0) ? JSONValue.bool(true) : nil }) { _, new in new }
            product[.isVirtualDevice] = identity.isVirtual == true ? .bool(true) : nil
            identifiers = .mapping(product)
        }

        static func number(_ value: some FixedWidthInteger) -> JSONValue? { value == 0 ? nil : .integer(Int128(value)) }
        static func text(_ value: String) -> JSONValue? { value.isEmpty ? nil : .string(value) }

        func report(_ interfaces: [Self]) -> JSONValue {
            let builtInPointer = identity.isBuiltIn == true && traits.contains(.pointer)
            let manufacturer = identity.manufacturer
            let product = identity.product
            let apple = builtInPointer || identity.isApple || product?.contains("Apple Internal ") == true || (manufacturer == "Apple" && product == "Headset")
            let facts: [MappingField: Bool] = [
                .isBuiltInKeyboard: traits.contains(.builtInKeyboard), .isBuiltInPointingDevice: builtInPointer, .isBuiltInTouchBar: traits.contains(.touchBar),
                .isApple: apple && identity.isVirtual != true
            ]
            var result = facts.compactMapValues { $0 ? JSONValue.bool(true) : nil }
            result[.deviceID] = .integer(Int128(id))
            result[.deviceIdentifiers] = identifiers
            result[.locationID] = details[.locationID]
            result[.serialNumber] = details[.serialNumber]
            result[.transport] = details[.transport]
            result[.manufacturer] = manufacturer.flatMap(Self.text)
            result[.product] = product.flatMap(Self.text)
            let values = Array(interfaces.map(\.details).filter { $0 != .object([:]) }.uniqued())
            result[.deviceDetails] = values.isEmpty ? nil : .array(values)
            let ids = Set(interfaces.flatMap(\.controls)).sorted().map { JSONValue.integer(Int128($0)) }
            result[.connectedDeviceCapabilities] = ids.isEmpty ? nil : .mapping([.hidpp: .mapping([.divertableControlIDs: .array(ids)])])
            return .mapping(result)
        }
    }
}
