private import Algorithms
public import CoreHID
private import CryptoKit
private import Encoding
public import Foundation
private import IOKit.hid
private import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    public struct Descriptor: Sendable {
        public struct Collection: Equatable, Identifiable, Sendable {
            public let id: Int
            public let parent: Int?
            public let usage: HIDUsage?
            public let type: UInt8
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
            public let flags: UInt32
            public let usagePage: UInt16?

            fileprivate let usages: [Usages]

            public var isConstant: Bool { flags & UInt32(kIOHIDElementFlagsConstantMask) != 0 }
            public var isVariable: Bool { flags & UInt32(kIOHIDElementFlagsVariableMask) != 0 }
            public var isRelative: Bool { flags & UInt32(kIOHIDElementFlagsRelativeMask) != 0 }
            public var hasNullState: Bool { flags & UInt32(kIOHIDElementFlagsNullStateMask) != 0 }
            public var usageCount: Int { usages.last?.positions.upperBound ?? 0 }

            public func usage(at position: Int) -> HIDUsage? {
                let index = (0..<(isVariable ? count : usageCount)).contains(position) ? min(position, usageCount - 1) : usageCount
                return usages[usages.partitioningIndex { $0.positions.upperBound > index }...].first?.usage(at: index)
            }

            func positions(of usage: HIDUsage) -> (first: Int, last: Int)? {
                usage.usage.flatMap { value in
                    let matches = usages.lazy.compactMap { group -> Int? in
                        let index = group.positions.lowerBound + (Int(value) - Int(group.first))
                        return group.page == usage.page && group.positions.contains(index) && (!isVariable || index < count) ? index : nil
                    }
                    return matches.first.flatMap { first in matches.last.map { last in (first, isVariable && last == usageCount - 1 ? count - 1 : last) } }
                }
            }

            func holds(page: UInt16) -> Bool { usagePage == page || usages.contains { $0.page == page } }
        }

        private struct Layout: Sendable {
            var bits: Int? = 0
            var application: Int??
            var indices: [Int] = []

            mutating func append(dataField: Int?, endingAt end: Int, root: Int?) {
                bits = end
                switch dataField {
                case let index?:
                    application = indices.isEmpty || application == .some(root) ? .some(root) : nil
                    indices.append(index)
                case nil: ()
                }
            }
        }

        public let bytes: Data
        public let registryID: UInt64?
        public let vendorID: UInt32?
        public let vendorIDSource: UInt32?
        public let productID: UInt32?
        public let usages: [HIDUsage]
        public let usbInterfaceNumber: UInt8?
        public let standardType: Int?
        public let keyboardLayoutValue: Int?
        public let primaryUsage: HIDUsage?
        public let transport: HIDDeviceTransport?
        public let versionNumber: UInt64?
        public let locationID: UInt64?
        public let isBuiltIn: Bool?
        public let isVirtual: Bool?
        public let localizationCode: HIDDeviceLocalizationCode?
        public let product: String?
        public let manufacturer: String?
        public let modelNumber: String?
        public let serialNumber: String?
        public let uniqueID: String?
        public let physicalDeviceUniqueID: String?
        public let hidRMHash: Data?

        public let fields: [Field]
        public let collections: [Collection]
        public let failure: Failure?

        package let hasCompleteInput: Bool

        private let layouts: [HIDReportType: [HIDReportID?: Layout]]

        init(
            bytes: Data, vendorID: UInt32? = nil, productID: UInt32? = nil, usages: [HIDUsage] = [], usbInterfaceNumber: UInt8? = nil, standardType: Int? = nil, keyboardLayoutValue: Int? = nil,
            primaryUsage: HIDUsage? = nil, transport: HIDDeviceTransport? = nil, versionNumber: UInt64? = nil, locationID: UInt64? = nil, isBuiltIn: Bool? = nil,
            localizationCode: HIDDeviceLocalizationCode? = nil, product: String? = nil, manufacturer: String? = nil, modelNumber: String? = nil, serialNumber: String? = nil, uniqueID: String? = nil,
            registryID: UInt64? = nil, service: RegistryEntry.Device? = nil, property: (String) -> Any? = { _ in nil }
        ) {
            func read(_ key: String) -> Any? { property(key) ?? service?.entry.property(key) }
            let link = transport?.normalized ?? (read(kIOHIDTransportKey) as? String).map(HIDDeviceTransport.init(property:))
            var parser = Parser()
            parser.read(bytes.bytes)
            (self.bytes, self.primaryUsage, self.transport) = (bytes, primaryUsage, link)
            self.usages = Array(HIDUsage.declared(primaryUsage, usages).uniqued())
            self.registryID = service?.id ?? (registryID == 0 ? nil : registryID)
            self.vendorID = vendorID ?? RegistryEntry.integer(read(kIOHIDVendorIDKey))
            vendorIDSource = RegistryEntry.integer(read(kIOHIDVendorIDSourceKey))
            self.productID = productID ?? RegistryEntry.integer(read(kIOHIDProductIDKey))
            self.versionNumber = versionNumber ?? RegistryEntry.integer(read(kIOHIDVersionNumberKey))
            self.locationID = locationID ?? RegistryEntry.integer(read(kIOHIDLocationIDKey))
            self.usbInterfaceNumber = usbInterfaceNumber ?? (link == .usb ? RegistryEntry.usbInterfaceNumber(for: service, read: read) : nil)
            self.standardType = standardType ?? RegistryEntry.integer(read(kIOHIDStandardTypeKey))
            self.keyboardLayoutValue = keyboardLayoutValue ?? RegistryEntry.integer(read(kIOHIDKeyboardLayoutValueKey))
            self.localizationCode = localizationCode ?? RegistryEntry.integer(read(kIOHIDCountryCodeKey)).flatMap(HIDDeviceLocalizationCode.init(country:))
            self.isBuiltIn = isBuiltIn ?? RegistryEntry.flag(read(kIOHIDBuiltInKey))
            isVirtual = RegistryEntry.flag(read(kIOHIDVirtualHIDevice))
            self.product = product ?? read(kIOHIDProductKey) as? String
            self.manufacturer = manufacturer ?? read(kIOHIDManufacturerKey) as? String
            self.modelNumber = modelNumber ?? read(kIOHIDModelNumberKey) as? String
            self.serialNumber = serialNumber ?? read(kIOHIDSerialNumberKey) as? String
            self.uniqueID = uniqueID ?? read(kIOHIDUniqueIDKey) as? String
            physicalDeviceUniqueID = read(kIOHIDPhysicalDeviceUniqueIDKey) as? String
            hidRMHash = (read(kIOHIDDeviceHIDRMHashKey) as? Data).flatMap { $0.count == SHA256.Digest.byteCount ? $0 : nil }
            fields = parser.fields
            collections = parser.collections
            failure = parser.failure
            layouts = parser.layouts
            hasCompleteInput = parser.layouts[.input]?.values.allSatisfy { $0.bits != nil } == true
            extendLifetime(service)
        }

        var inputIDs: some Sequence<HIDReportID?> { layouts[.input, default: [:]].lazy.filter { $0.value.bits != nil }.map(\.key) }

        func fieldIndices(_ type: HIDReportType, id: HIDReportID?) -> [Int] { layouts[type]?[id]?.indices ?? [] }

        func ancestors(of field: Field) -> some Sequence<Collection> {
            sequence(state: field.collection) { [collections] index in
                let current = index.flatMap { collections.indices.contains($0) ? collections[$0] : nil }
                index = current?.parent
                return current
            }
        }

        public func ancestry(of field: Field) -> [Collection] { ancestors(of: field).reversed() }

        public func payloadLength(_ type: HIDReportType, id: HIDReportID?) -> Int? { layouts[type]?[id]?.bits.map { ($0 - 1) / UInt8.bitWidth + 1 } }
        public func wireLength(_ type: HIDReportType, id: HIDReportID?) -> Int? { payloadLength(type, id: id).map { $0 + (id == nil ? 0 : 1) } }

        func application(of report: HIDReport) -> Int?? { layouts[report.type]?[report.id]?.application }

        func require(_ report: HIDReport) throws(DeviceError) {
            let length = try DeviceError.require(wireLength(report.type, id: report.id), or: .unsupportedReport)
            try DeviceError.require(report.wireBytes.count == length, .malformed(report.wireBytes, offset: min(length, report.wireBytes.count)))
        }

        func supports(_ usage: HIDUsage) -> Bool { usages.contains(where: usage.matches) || collections.contains { $0.usage.map(usage.matches) == true } }
    }
}

extension HIDUsage {
    static func declared(_ primary: Self?, _ reported: [Self]) -> some Sequence<Self> { chain([primary].compacted(), reported) }
    func matches(_ candidate: Self) -> Bool { page == candidate.page && (usage == nil || usage == candidate.usage) }
}

extension Int8 { init(hidExponent: UInt32) { self = Int8(truncatingIfNeeded: hidExponent << 4) >> 4 } }

extension HIDConnection.Descriptor {
    private struct Parser {
        struct Item {
            let offset: Int
            let tag: UInt8
            let width: Int
            let value: UInt32

            init(_ bytes: borrowing RawSpan, at offset: Int) throws(Failure) {
                let prefix = bytes.load(fromByteOffset: offset, as: UInt8.self)
                self.offset = offset
                tag = prefix & 0xFC
                width = prefix & 3 == 3 ? 4 : Int(prefix & 3)
                try Failure.require(prefix != 0xFE, Failure(offset: offset, cause: .unsupported))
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

            mutating func update(_ item: Item) throws(Failure) {
                switch item.tag {
                case 0x04: page = try item.require(UInt16(exactly: item.value), or: .invalidRange)
                case 0x14: logicalMinimum = item.signed
                case 0x24: logicalMaximum = item
                case 0x34: physicalMinimum = item.signed
                case 0x44: physicalMaximum = item
                case 0x54: exponent = Int8(hidExponent: item.value)
                case 0x64: unit = item.value
                case 0x74: size = Int(item.value)
                case 0x84: reportID = try item.require(item.width == MemoryLayout<HIDReportID.RawValue>.size ? HIDReportID(rawValue: UInt8(item.value)) : nil, or: .invalidID)
                case 0x94: count = Int(item.value)
                default: throw Failure(offset: item.offset, cause: .unsupported)
                }
            }
        }

        struct Locals {
            var entries: [Field.Usages] = []
            var bound: (item: Item, page: UInt16)?
            var delimiter: (offset: Int, index: Int)?
            var hasAliases = false

            var unfinished: Int? { bound?.item.offset ?? delimiter?.offset }

            mutating func update(_ item: Item, page: UInt16?) throws(Failure) {
                switch item.tag {
                case 0x08, 0x18, 0x28:
                    let page = try item.require(item.usagePage ?? page, or: .invalidRange)
                    switch (item.tag, bound) {
                    case (0x08, _): try append(page, item.usage...item.usage, item)
                    case (_, nil): bound = (item, page)
                    case (_, let previous?):
                        let (lower, upper) = item.tag == 0x18 ? (item, previous.item) : (previous.item, item)
                        try item.require(lower.tag != upper.tag && previous.page == page && lower.usagePage == upper.usagePage && lower.usage <= upper.usage, .invalidRange)
                        bound = nil
                        try append(page, lower.usage...upper.usage, item)
                    }
                case 0xA8:
                    try item.require(bound == nil, .invalidRange)
                    switch (item.value, delimiter) {
                    case (1, nil): delimiter = (item.offset, entries.count)
                    case (0, let group?) where entries.count > group.index:
                        delimiter = nil
                        hasAliases = true
                    default: throw Failure(offset: item.offset, cause: .invalidRange)
                    }
                case 0x38, 0x48, 0x58, 0x78, 0x88, 0x98: break
                default: throw Failure(offset: item.offset, cause: .unsupported)
                }
            }

            private mutating func append(_ page: UInt16, _ values: ClosedRange<UInt16>, _ item: Item) throws(Failure) {
                let start = entries.last?.positions.upperBound ?? 0
                let (end, overflow) = start.addingReportingOverflow(delimiter == nil ? values.count : 1)
                try item.require(!overflow, .overflow)
                switch delimiter {
                case let group? where group.index != entries.count: break
                default: entries.append(Field.Usages(page: page, first: values.lowerBound, positions: start..<end))
                }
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
        var numbered: Bool?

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
            case 0xA4:
                try item.require(item.width == 0, .unbalancedGlobals)
                stack.append(globals)
            case 0xB4: globals = try item.require(item.width == 0 ? stack.popLast() : nil, or: .unbalancedGlobals)
            case _ where item.tag & 0x0C == 4: try globals.update(item)
            case _ where item.tag & 0x0C == 8: try locals.update(item, page: globals.page)
            default:
                defer { locals = Locals() }
                try Failure.require(locals.unfinished == nil, Failure(offset: locals.unfinished ?? item.offset, cause: .invalidRange))
                try main(item)
            }
        }

        private mutating func main(_ item: Item) throws(Failure) {
            switch item.tag {
            case 0xA0:
                let type = try item.require(UInt8(exactly: item.value), or: .unbalancedCollections)
                try item.require(!locals.hasAliases || item.value != kIOHIDElementCollectionTypeApplication.rawValue, .invalidRange)
                let usage = locals.entries.first?.usage(at: 0) ?? globals.page.map { HIDUsage(page: $0, usage: nil) }
                let id = collections.count
                collections.append(Collection(id: id, parent: path.last, usage: usage, type: type))
                path.append(id)
            case 0xC0: try item.require(item.width == 0 && path.popLast() != nil, .unbalancedCollections)
            case 0x80: try field(.input, item)
            case 0x90: try field(.output, item)
            case 0xB0: try field(.feature, item)
            default: throw Failure(offset: item.offset, cause: .unsupported)
            }
        }

        private mutating func field(_ type: HIDReportType, _ item: Item) throws(Failure) {
            let id = globals.reportID
            try item.require(!locals.hasAliases || item.value & UInt32(kIOHIDElementFlagsVariableMask) != 0, .invalidRange)
            try item.require(numbered == nil || numbered == (id != nil), .mixedNumbering)
            numbered = id != nil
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
            case (nil, _): break
            case (_, let cause?):
                failure = failure ?? Failure(offset: item.offset, cause: cause)
                layouts[type, default: [:]][id] = Layout(bits: nil)
            case (let start?, nil):
                let field = Field(
                    type: type, reportID: id, collection: path.last, offset: start, size: globals.size, count: globals.count, logicalMinimum: globals.logicalMinimum, logicalMaximum: logicalMaximum,
                    physicalMinimum: implicit ? globals.logicalMinimum : globals.physicalMinimum, physicalMaximum: implicit ? logicalMaximum : physicalMaximum, unit: globals.unit,
                    unitExponent: globals.exponent, flags: item.value, usagePage: globals.page, usages: locals.entries)
                layouts[type, default: [:]][id, default: Layout()].append(dataField: field.isConstant ? nil : fields.count, endingAt: end, root: path.first)
                fields.append(field)
            }
        }
    }
}
