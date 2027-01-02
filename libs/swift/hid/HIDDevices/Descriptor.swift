private import Algorithms
public import CoreHID
private import CryptoKit
public import Encoding
public import Foundation
public import Host
private import IOKit.hid
private import IOKit.hidsystem
private import IOKit.usb
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    @dynamicMemberLookup public struct Descriptor: Sendable {
        public struct Collection: Equatable, Identifiable, Sendable {
            public enum Kind: UInt8, Sendable {
                case physical
                case application
                case logical
                case report
                case namedArray
                case usageSwitch
                case usageModifier
            }

            public let id: Int
            public let parent: Int?
            public let usage: HIDUsage?
            public let type: OpenEnum<Kind>
        }

        public struct Failure: Error, Equatable, Sendable {
            public enum Cause: Equatable, Sendable {
                case truncated
                case unsupported
                case invalidID
                case mixedNumbering
                case invalidRange
                case invalidExtent
                case unbalancedGlobals
                case unbalancedCollections
                case overflow
            }

            public let offset: Int
            public let cause: Cause
        }

        public struct Field: Sendable {
            @MemberwiseInit(.public) public struct Flags: OptionSet, Hashable, Sendable {
                public static let constant = Self(rawValue: UInt32(kIOHIDElementFlagsConstantMask))
                public static let variable = Self(rawValue: UInt32(kIOHIDElementFlagsVariableMask))
                public static let relative = Self(rawValue: UInt32(kIOHIDElementFlagsRelativeMask))
                public static let wraps = Self(rawValue: UInt32(kIOHIDElementFlagsWrapMask))
                public static let nonLinear = Self(rawValue: UInt32(kIOHIDElementFlagsNonLinearMask))
                public static let noPreferredState = Self(rawValue: UInt32(kIOHIDElementFlagsNoPreferredMask))
                public static let nullState = Self(rawValue: UInt32(kIOHIDElementFlagsNullStateMask))
                public static let volatile = Self(rawValue: UInt32(kIOHIDElementFlagsVolativeMask))
                public static let bufferedBytes = Self(rawValue: UInt32(kIOHIDElementFlagsBufferedByteMask))

                public let rawValue: UInt32
            }

            fileprivate struct Usages: Sendable {
                let page: UInt16
                let first: UInt16
                let positions: Range<Int>

                func usage(at index: Int) -> HIDUsage { HIDUsage(page: page, usage: first + UInt16(index - positions.lowerBound)) }
            }

            public let type: HIDReportType
            public let reportID: HIDReportID?
            public let collection: Int?
            public let offset: Int
            public let size: Int
            public let count: Int
            public let logicalMinimum: Int64?
            public let logicalMaximum: Int64?
            public let physicalMinimum: Int64?
            public let physicalMaximum: Int64?
            public let unit: UInt32?
            public let unitExponent: Int8?
            public let flags: Flags
            public let usagePage: UInt16?

            fileprivate let usages: [Usages]

            public var isConstant: Bool { flags.contains(.constant) }
            public var isVariable: Bool { flags.contains(.variable) }
            public var isRelative: Bool { flags.contains(.relative) }
            public var hasNullState: Bool { flags.contains(.nullState) }
            public var usageCount: Int { usages.last?.positions.upperBound ?? 0 }

            public func usage(at position: Int) -> HIDUsage? {
                let index = (0..<(isVariable ? count : usageCount)).contains(position) ? min(position, usageCount - 1) : usageCount
                return usages[usages.partitioningIndex { $0.positions.upperBound > index }...].first?.usage(at: index)
            }

            package func positions(of usage: HIDUsage) -> [Range<Int>] {
                usage.usage.map { value in
                    usages.compactMap { group in
                        let index = group.positions.lowerBound + (Int(value) - Int(group.first))
                        let matches = group.page == usage.page && group.positions.contains(index) && (!isVariable || index < count)
                        return matches ? index..<(isVariable && index == usageCount - 1 ? count : index + 1) : nil
                    }
                } ?? []
            }

            func holds(page: UInt16) -> Bool { usagePage == page || usages.contains { $0.page == page } }
        }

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

            fileprivate init(_ properties: Properties, service: RegistryEntry?, read: (String) -> Any?) {
                let transport = properties.transport?.platformName ?? read(kIOHIDTransportKey) as? String
                vendorID = properties.vendorID ?? RegistryEntry.integer(read(kIOHIDVendorIDKey))
                vendorIDSource = RegistryEntry.integer(read(kIOHIDVendorIDSourceKey))
                productID = properties.productID ?? RegistryEntry.integer(read(kIOHIDProductIDKey))
                versionNumber = properties.versionNumber ?? RegistryEntry.integer(read(kIOHIDVersionNumberKey))
                product = properties.product ?? read(kIOHIDProductKey) as? String
                manufacturer = properties.manufacturer ?? read(kIOHIDManufacturerKey) as? String
                modelNumber = properties.modelNumber ?? read(kIOHIDModelNumberKey) as? String
                serialNumber = properties.serialNumber ?? read(kIOHIDSerialNumberKey) as? String
                uniqueID = properties.uniqueID ?? read(kIOHIDUniqueIDKey) as? String
                physicalDeviceUniqueID = read(kIOHIDPhysicalDeviceUniqueIDKey) as? String
                hidRMHash = (read(kIOHIDDeviceHIDRMHashKey) as? Data).flatMap { $0.count == SHA256.Digest.byteCount ? $0 : nil }
                isBuiltIn = properties.isBuiltIn ?? RegistryEntry.flag(read(kIOHIDBuiltInKey))
                isVirtual = RegistryEntry.flag(read(kIOHIDVirtualHIDevice))
                locationID = properties.locationID ?? RegistryEntry.integer(read(kIOHIDLocationIDKey))
                usbInterfaceNumber = properties.usbInterfaceNumber ?? (transport == kIOHIDTransportUSBValue ? USBNode.number(for: service, read: read) : nil)
                transportName = transport
                primary = properties.primaryUsage.map(Usage.init)
                reported = HIDUsage.declared(properties.primaryUsage, properties.usages).map(\.canonical).uniqued().map(Usage.init)
            }

            public var categories: Set<DeviceModel.Category> {
                Set(
                    usages.compactMap { usage in
                        switch usage {
                        case .digitizers(.touchPad): .trackpad
                        case .genericDesktop(.keyboard), .genericDesktop(.keypad): .keyboard
                        case .genericDesktop(.mouse): .mouse
                        case .genericDesktop(.gamepad), .genericDesktop(.joystick), .genericDesktop(.multiAxisController): .controller
                        default: nil
                        }
                    })
            }

            public var model: DeviceModel.Identifier? { .init(vendorID: vendorID, productID: productID) }

            public var identities: Set<Accessory.Identity> {
                let (physical, unique) = (physicalDeviceUniqueID.flatMap { $0.isEmpty ? nil : $0 }, uniqueID.flatMap { $0.isEmpty ? nil : $0 })
                let addresses: [Accessory.Identity?] =
                    switch transport {
                    case .bluetooth, .bluetoothLowEnergy, .bluetoothAACP: [physical, unique, serialNumber].map { identifier in identifier.flatMap(Accessory.Identity.address(of:)) }
                    default: []
                    }
                let durable: [Accessory.Identity?] = [physical.map(Accessory.Identity.physical), unique.map(Accessory.Identity.unique), .serial(serialNumber, vendor: vendorID)]
                let kinds = categories
                return isBuiltIn == true && kinds.count == 1 ? Set(kinds.map(Accessory.Identity.builtIn)) : Set((durable + addresses).compactMap(\.self))
            }

            public var transport: HIDDeviceTransport? { transportName.map(HIDDeviceTransport.init(property:)) }
            public var primaryUsage: HIDUsage? { primary?.value }
            public var usages: [HIDUsage] { reported.map(\.value) }
        }

        @MemberwiseInit(.internal, optionalsDefaultNil: true) struct Properties: Sendable {
            let vendorID: UInt32?
            let productID: UInt32?
            @Init(default: []) let usages: [HIDUsage]
            let usbInterfaceNumber: UInt8?
            let standardType: Int?
            let keyboardLayoutValue: Int?
            let primaryUsage: HIDUsage?
            let transport: HIDDeviceTransport?
            let versionNumber: UInt64?
            let locationID: UInt64?
            let isBuiltIn: Bool?
            let localizationCode: HIDDeviceLocalizationCode?
            let product: String?
            let manufacturer: String?
            let modelNumber: String?
            let serialNumber: String?
            let uniqueID: String?
        }

        package enum Tag: UInt8, Sendable {
            case usagePage = 0x04
            case usage = 0x08
            case logicalMinimum = 0x14
            case usageMinimum = 0x18
            case logicalMaximum = 0x24
            case usageMaximum = 0x28
            case physicalMinimum = 0x34
            case designatorIndex = 0x38
            case physicalMaximum = 0x44
            case designatorMinimum = 0x48
            case unitExponent = 0x54
            case designatorMaximum = 0x58
            case unit = 0x64
            case reportSize = 0x74
            case stringIndex = 0x78
            case input = 0x80
            case reportID = 0x84
            case stringMinimum = 0x88
            case output = 0x90
            case reportCount = 0x94
            case stringMaximum = 0x98
            case collection = 0xA0
            case push = 0xA4
            case delimiter = 0xA8
            case feature = 0xB0
            case pop = 0xB4
            case endCollection = 0xC0

            private var isSigned: Bool {
                switch self {
                case .logicalMinimum, .logicalMaximum, .physicalMinimum, .physicalMaximum: true
                default: false
                }
            }

            package func encoded(_ value: Int) -> [UInt8] {
                let width =
                    [1, 2].first { width in
                        let limit = 1 << (width * UInt8.bitWidth)
                        return (isSigned ? -limit / 2..<limit / 2 : 0..<limit).contains(value)
                    } ?? 4
                return [rawValue | UInt8(min(width, 3))] + (0..<width).map { index in UInt8(truncatingIfNeeded: value >> (index * UInt8.bitWidth)) }
            }

            package static func group(_ usage: HIDUsage, as kind: Collection.Kind, _ items: [[UInt8]]) -> [UInt8] {
                let opening = [Self.usagePage.encoded(Int(usage.page)), Self.usage.encoded(Int(usage.usage ?? 0)), Self.collection.encoded(Int(kind.rawValue))]
                return Array((opening + items + [[Self.endCollection.rawValue]]).joined())
            }
        }

        private struct Layout: Sendable {
            var bits: Int? = 0
            var application: Int??
            var indices: [Int] = []

            mutating func append(_ data: [Int], endingAt end: Int, root: Int?) {
                let isShared = indices.isEmpty || application == .some(root)
                bits = end
                application = data.isEmpty ? application : isShared ? .some(root) : nil
                indices += data
            }
        }

        public let bytes: Data
        public let registryID: UInt64?
        public let identity: Identity
        public let standardType: Int?
        public let keyboardLayoutValue: Int?
        public let localizationCode: HIDDeviceLocalizationCode?

        public let fields: [Field]
        public let collections: [Collection]
        public let failure: Failure?

        package let hasCompleteInput: Bool

        private let layouts: [HIDReportType: [HIDReportID?: Layout]]

        public init(bytes: Data) { self.init(bytes: bytes, .init()) }

        init(bytes: Data, _ properties: Properties, registryID: UInt64? = nil, service: RegistryEntry? = nil, property: (String) -> Any? = { _ in nil }) {
            func read(_ key: String) -> Any? { property(key) ?? service?[key] }
            var parser = Parser()
            parser.read(bytes.bytes)
            self.bytes = bytes
            self.registryID = service?.id ?? (registryID == 0 ? nil : registryID)
            identity = Identity(properties, service: service, read: read)
            standardType = properties.standardType ?? RegistryEntry.integer(read(kIOHIDStandardTypeKey))
            keyboardLayoutValue = properties.keyboardLayoutValue ?? RegistryEntry.integer(read(kIOHIDKeyboardLayoutValueKey))
            localizationCode = properties.localizationCode ?? RegistryEntry.integer(read(kIOHIDCountryCodeKey)).flatMap(HIDDeviceLocalizationCode.init(country:))
            (fields, collections, failure, layouts) = (parser.fields, parser.collections, parser.failure, parser.layouts)
            hasCompleteInput = parser.layouts[.input]?.values.allSatisfy { $0.bits != nil } == true
            extendLifetime(service)
        }

        public subscript<Value>(dynamicMember path: KeyPath<Identity, Value>) -> Value { identity[keyPath: path] }

        package var inputIDs: some Sequence<HIDReportID?> { layouts[.input, default: [:]].lazy.filter { $0.value.bits != nil }.map(\.key) }

        package func fieldIndices(_ type: HIDReportType, id: HIDReportID?) -> [Int] { layouts[type]?[id]?.indices ?? [] }

        func ancestors(of field: Field) -> some Sequence<Collection> {
            sequence(state: field.collection) { [collections] index in
                let current = index.flatMap { collections.indices.contains($0) ? collections[$0] : nil }
                index = current?.parent
                return current
            }
        }

        public func ancestry(of field: Field) -> [Collection] { ancestors(of: field).reversed() }

        public func resolutionMultiplier(for control: Field, reports: [HIDReport]) throws(DeviceError) -> Double {
            func scope(_ field: Field) -> Int? { ancestors(of: field).first { $0.type == .known(.logical) }?.id }
            let group = scope(control)
            let candidates = fields.lazy.filter { field in
                field.type == .feature && field.isVariable && !field.isConstant && scope(field) == group && (group != nil || field.reportID == control.reportID)
            }.flatMap { field in field.positions(of: .genericDesktop(.resolutionMultiplier)).map { (field, $0) } }
            switch candidates.first {
            case nil: return 1
            case (let field, let range)?:
                try DeviceError.require(range.count == 1 && candidates.dropFirst().isEmpty, .ambiguousReply)
                let report = try DeviceError.require(reports.last { $0.type == .feature && $0.id == field.reportID }, or: .unanswered)
                try require(report)
                let value = try DeviceError.require(field.value(at: range.lowerBound, in: report), or: .unsupportedReport)
                let low = field.logicalMinimum ?? 0
                let high = try DeviceError.require(field.logicalMaximum, or: .unsupportedReport)
                try DeviceError.require(low < high && value >= low && value <= high, .unsupportedReport)
                let fraction = Double(value - low) / Double(high - low)
                let start = Double(field.physicalMinimum ?? low)
                let result = start.addingProduct(fraction, Double(field.physicalMaximum ?? high) - start) * pow(10.0, Double(field.unitExponent ?? 0))
                try DeviceError.require(result != 0, .unsupportedReport)
                return result
            }
        }

        public func payloadLength(_ type: HIDReportType, id: HIDReportID?) -> Int? { layouts[type]?[id]?.bits.map { ($0 - 1) / UInt8.bitWidth + 1 } }
        public func wireLength(_ type: HIDReportType, id: HIDReportID?) -> Int? { payloadLength(type, id: id).map { $0 + (id == nil ? 0 : 1) } }

        func application(of report: HIDReport) -> Int?? { layouts[report.type]?[report.id]?.application }

        func require(_ report: HIDReport) throws(DeviceError) {
            let length = try DeviceError.require(wireLength(report.type, id: report.id), or: .unsupportedReport)
            try DeviceError.require(report.wireBytes.count == length, .malformed(report.wireBytes, offset: min(length, report.wireBytes.count)))
        }

        func supports(_ usage: HIDUsage) -> Bool { identity.usages.contains(where: usage.matches) || collections.contains { $0.usage.map(usage.matches) == true } }
    }
}

extension HIDConnection.Descriptor {
    enum USBNode: Hashable {
        case interface(id: UInt64, number: UInt8?)
        case device
        case ambiguous

        init(parents: [Self]) { self = Set(parents).count == 1 ? parents[0] : .ambiguous }

        var interfaceNumber: UInt8? {
            switch self {
            case .interface(_, let number): number
            case .device, .ambiguous: nil
            }
        }

        fileprivate static func number(for service: RegistryEntry?, read: (String) -> Any?) -> UInt8? {
            switch read(kUSBHostMatchingPropertyInterfaceNumber) {
            case let value?: return RegistryEntry.integer(value)
            case nil:
                do throws(DeviceError) {
                    return try service?.parents(
                        or: DeviceError.inputLost,
                        until: { parent, id in
                            switch (parent.conforms(to: kIOUSBHostInterfaceClassName), parent.conforms(to: kIOUSBHostDeviceClassName)) {
                            case (true, _): .interface(id: id, number: RegistryEntry.integer(parent[kUSBHostMatchingPropertyInterfaceNumber]))
                            case (false, true): .device
                            case (false, false): parent.conforms(to: kIOHIDDeviceKey) ? .ambiguous : nil
                            }
                        }, merging: Self.init(parents:)
                    ).interfaceNumber
                } catch { return nil }
            }
        }
    }

    private struct Parser {
        struct Item {
            let offset: Int
            let tag: Tag
            let width: Int
            let value: UInt32

            init(_ bytes: borrowing RawSpan, at offset: Int) throws(Failure) {
                let prefix = bytes.load(fromByteOffset: offset, as: UInt8.self)
                self.offset = offset
                tag = try Failure.require(Tag(rawValue: prefix & ~3), or: Failure(offset: offset, cause: .unsupported))
                width = prefix & 3 == 3 ? 4 : Int(prefix & 3)
                try Failure.require(bytes.byteCount - offset > width, Failure(offset: offset, cause: .truncated))
                value =
                    switch width {
                    case 0: 0
                    case 1: UInt32(bytes.load(fromByteOffset: offset + 1, as: UInt8.self))
                    case 2: UInt32(bytes.load(fromByteOffset: offset + 1, as: UInt16.self, .littleEndian))
                    default: bytes.load(fromByteOffset: offset + 1, as: UInt32.self, .littleEndian)
                    }
            }

            var signed: Int64 {
                switch width {
                case 1: Int64(Int8(truncatingIfNeeded: value))
                case 2: Int64(Int16(truncatingIfNeeded: value))
                default: Int64(Int32(bitPattern: value))
                }
            }

            func maximum(after minimum: Int64?) -> Int64 { (minimum ?? 0) < 0 ? signed : Int64(value) }

            var usagePage: UInt16? { width == MemoryLayout<UInt32>.size ? UInt16(value >> UInt16.bitWidth) : nil }
            var usage: UInt16 { UInt16(truncatingIfNeeded: value) }

            func require(_ condition: Bool, _ cause: Failure.Cause) throws(Failure) { try Failure.require(condition, Failure(offset: offset, cause: cause)) }
            func require<Value>(_ value: Value?, or cause: Failure.Cause) throws(Failure) -> Value { try Failure.require(value, or: Failure(offset: offset, cause: cause)) }
        }

        struct Globals {
            var page: UInt16?
            var reportID: HIDReportID?
            var size = 0
            var count = 0
            var logicalMinimum: Int64?
            var logicalMaximum: Item?
            var physicalMinimum: Int64?
            var physicalMaximum: Item?
            var unit: UInt32?
            var exponent: Int8?
        }

        struct Locals {
            var entries: [Field.Usages] = []
            var bound: (item: Item, page: UInt16)?
            var delimiter: (offset: Int, index: Int)?
            var hasAliases = false

            var unfinished: Int? { bound?.item.offset ?? delimiter?.offset }

            func finish(_ item: Item) throws(Failure) { try Failure.require(unfinished == nil, Failure(offset: unfinished ?? item.offset, cause: .invalidRange)) }

            mutating func usage(_ item: Item, page: UInt16?) throws(Failure) {
                let page = try item.require(item.usagePage ?? page, or: .invalidRange)
                switch (item.tag, bound) {
                case (.usage, _): try append(page, item.usage...item.usage, item)
                case (_, nil): bound = (item, page)
                case (_, let previous?):
                    let (lower, upper) = item.tag == .usageMinimum ? (item, previous.item) : (previous.item, item)
                    try item.require(lower.tag != upper.tag && previous.page == page && lower.usagePage == upper.usagePage && lower.usage <= upper.usage, .invalidRange)
                    bound = nil
                    try append(page, lower.usage...upper.usage, item)
                }
            }

            mutating func delimit(_ item: Item) throws(Failure) {
                try item.require(bound == nil, .invalidRange)
                switch (item.value, delimiter) {
                case (1, nil): delimiter = (item.offset, entries.count)
                case (0, let group?) where entries.count > group.index:
                    delimiter = nil
                    hasAliases = true
                default: throw Failure(offset: item.offset, cause: .invalidRange)
                }
            }

            private mutating func append(_ page: UInt16, _ values: ClosedRange<UInt16>, _ item: Item) throws(Failure) {
                let start = entries.last?.positions.upperBound ?? 0
                let (end, overflow) = start.addingReportingOverflow(delimiter == nil ? values.count : 1)
                try item.require(!overflow, .overflow)
                let isAlias = delimiter.map { group in group.index != entries.count } == true
                entries += isAlias ? [] : [Field.Usages(page: page, first: values.lowerBound, positions: start..<end)]
            }
        }

        var globals = Globals()
        var stack: [Globals] = []
        var locals = Locals()
        var path: [Int] = []
        var fields: [Field] = []
        var collections: [Collection] = []
        var layouts: [HIDReportType: [HIDReportID?: Layout]] = [:]
        var failure: Failure?
        var isNumbered: Bool?

        mutating func read(_ bytes: borrowing RawSpan) {
            var offset = 0
            do throws(Failure) {
                while offset < bytes.byteCount {
                    let item = try Item(bytes, at: offset)
                    try consume(item)
                    offset += 1 + item.width
                }
                try Failure.require(stack.isEmpty, Failure(offset: offset, cause: .unbalancedGlobals))
                try Failure.require(path.isEmpty, Failure(offset: offset, cause: .unbalancedCollections))
                try Failure.require(locals.unfinished == nil && locals.entries.isEmpty, Failure(offset: locals.unfinished ?? offset, cause: .invalidRange))
            } catch {
                failure = failure ?? error
                layouts.removeAll()
            }
        }

        private mutating func consume(_ item: Item) throws(Failure) {
            switch item.tag {
            case .push:
                try item.require(item.width == 0, .unbalancedGlobals)
                stack.append(globals)
            case .pop: globals = try item.require(item.width == 0 ? stack.popLast() : nil, or: .unbalancedGlobals)
            case .usagePage: globals.page = try item.require(UInt16(exactly: item.value), or: .invalidRange)
            case .logicalMinimum: globals.logicalMinimum = item.signed
            case .logicalMaximum: globals.logicalMaximum = item
            case .physicalMinimum: globals.physicalMinimum = item.signed
            case .physicalMaximum: globals.physicalMaximum = item
            case .unitExponent: globals.exponent = Int8(hidExponent: item.value)
            case .unit: globals.unit = item.value
            case .reportSize: globals.size = Int(item.value)
            case .reportID: globals.reportID = try item.require(item.width == MemoryLayout<HIDReportID.RawValue>.size ? HIDReportID(rawValue: UInt8(item.value)) : nil, or: .invalidID)
            case .reportCount: globals.count = Int(item.value)
            case .usage, .usageMinimum, .usageMaximum: try locals.usage(item, page: globals.page)
            case .delimiter: try locals.delimit(item)
            case .designatorIndex, .designatorMinimum, .designatorMaximum, .stringIndex, .stringMinimum, .stringMaximum: return
            case .collection:
                defer { locals = Locals() }
                try locals.finish(item)
                let type = try OpenEnum<Collection.Kind>(rawValue: item.require(UInt8(exactly: item.value), or: .unbalancedCollections))
                try item.require(!locals.hasAliases || type != .known(.application), .invalidRange)
                let usage = locals.entries.first?.usage(at: 0) ?? globals.page.map { HIDUsage(page: $0, usage: nil) }
                let id = collections.count
                collections.append(Collection(id: id, parent: path.last, usage: usage, type: type))
                path.append(id)
            case .endCollection:
                try locals.finish(item)
                try item.require(item.width == 0 && path.popLast() != nil, .unbalancedCollections)
                locals = Locals()
            case .input: try field(.input, item)
            case .output: try field(.output, item)
            case .feature: try field(.feature, item)
            }
        }

        private mutating func field(_ type: HIDReportType, _ item: Item) throws(Failure) {
            defer { locals = Locals() }
            try locals.finish(item)
            let id = globals.reportID
            try item.require(!locals.hasAliases || Field.Flags(rawValue: item.value).contains(.variable), .invalidRange)
            try item.require(isNumbered == nil || isNumbered == (id != nil), .mixedNumbering)
            isNumbered = id != nil
            let offset = layouts[type, default: [:]][id, default: Layout()].bits
            let (width, productOverflow) = globals.size.multipliedReportingOverflow(by: globals.count)
            let (end, sumOverflow) = (offset ?? 0).addingReportingOverflow(width)
            let logicalMaximum = globals.logicalMaximum?.maximum(after: globals.logicalMinimum)
            let physicalMaximum = globals.physicalMaximum?.maximum(after: globals.physicalMinimum)
            let implicit = globals.physicalMinimum == 0 && physicalMaximum == 0
            let cause: Failure.Cause? =
                switch (globals.logicalMinimum, logicalMaximum, globals.physicalMinimum, physicalMaximum) {
                case _ where productOverflow || sumOverflow: .overflow
                case _ where width == 0: .invalidExtent
                case (let lower?, let upper?, _, _) where upper < lower: .invalidRange
                case (_, _, let lower?, let upper?) where upper < lower: .invalidRange
                default: nil
                }
            switch (offset, cause) {
            case (nil, _): return
            case (_, let cause?):
                failure = failure ?? Failure(offset: item.offset, cause: cause)
                layouts[type, default: [:]][id] = Layout(bits: nil)
            case (let start?, nil):
                let field = Field(
                    type: type, reportID: id, collection: path.last, offset: start, size: globals.size, count: globals.count, logicalMinimum: globals.logicalMinimum, logicalMaximum: logicalMaximum,
                    physicalMinimum: implicit ? globals.logicalMinimum : globals.physicalMinimum, physicalMaximum: implicit ? logicalMaximum : physicalMaximum, unit: globals.unit,
                    unitExponent: globals.exponent, flags: Field.Flags(rawValue: item.value), usagePage: globals.page, usages: locals.entries)
                layouts[type, default: [:]][id, default: Layout()].append(field.isConstant ? [] : [fields.count], endingAt: end, root: path.first)
                fields.append(field)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDUsage {
    public var canonical: Self { Self(page: page, usage: usage) }

    init?(page: Any?, value: Any?) {
        let (group, number): (UInt16?, UInt16?) = (RegistryEntry.integer(page), RegistryEntry.integer(value))
        switch group {
        case let group? where value == nil || number != nil: self.init(page: group, usage: number)
        default: return nil
        }
    }

    var isProtected: Bool {
        switch canonical {
        case .genericDesktop(.keyboard), .genericDesktop(.keypad), .genericDesktop(.mouse), .genericDesktop(.pointer): true
        default: false
        }
    }

    static func declared(_ pairs: Any?) -> [Self] { (pairs as? [[String: Any]] ?? []).compactMap { pair in Self(page: pair[kIOHIDDeviceUsagePageKey], value: pair[kIOHIDDeviceUsageKey]) } }
    static func declared(_ primary: Self?, _ reported: [Self]) -> some Sequence<Self> { chain([primary].compacted(), reported) }
    func matches(_ candidate: Self) -> Bool { page == candidate.page && (usage == nil || usage == candidate.usage) }
}

extension Int8 { init(hidExponent: UInt32) { self = Int8(truncatingIfNeeded: hidExponent << 4) >> 4 } }

extension HIDDeviceTransport {
    private static let spellings: [(transport: Self, property: String)] = [
        (.usb, kIOHIDTransportUSBValue), (.bluetooth, kIOHIDTransportBluetoothValue), (.bluetoothLowEnergy, kIOHIDTransportBluetoothLowEnergyValue), (.bluetoothAACP, kIOHIDTransportBTAACPValue),
        (.aid, kIOHIDTransportAIDBValue), (.i2c, kIOHIDTransportI2CValue), (.spi, kIOHIDTransportSPIValue), (.serial, kIOHIDTransportSerialValue), (.iap, kIOHIDTransportIAPValue),
        (.airPlay, kIOHIDTransportAirPlayValue), (.spu, kIOHIDTransportSPUValue), (.fifo, kIOHIDTransportFIFOValue), (.inductiveInBand, kIOHIDTransportInductiveInBandValue),
        (.virtual, kIOHIDTransportVirtualValue)
    ]

    init(property: String) { self = Self.spellings.first { $0.property == property }?.transport ?? .unknown(property) }

    public var platformName: String? {
        switch self {
        case .unknown(let name): name
        default: Self.spellings.first { $0.transport == self }?.property
        }
    }
}
