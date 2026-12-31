private import Algorithms
public import CoreHID
private import Encoding
public import Foundation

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

                func value(at index: Int) -> UInt16 { first + UInt16(index - positions.lowerBound) }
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

            public var isConstant: Bool { flags & 1 != 0 }
            public var isVariable: Bool { flags & 2 != 0 }
            public var isRelative: Bool { flags & 4 != 0 }
            public var hasNullState: Bool { flags & 0x40 != 0 }
            public var usageCount: Int { usages.last?.positions.upperBound ?? 0 }

            public func usage(at position: Int) -> HIDUsage? {
                let index = (0..<(isVariable ? count : usageCount)).contains(position) ? min(position, usageCount - 1) : usageCount
                return usages[usages.partitioningIndex { $0.positions.upperBound > index }...].first.map { HIDUsage(page: $0.page, usage: $0.value(at: index)) }
            }

            func positions(of usage: HIDUsage) -> (first: Int, last: Int)? {
                let matches = usages.compactMap { group -> Int? in
                    usage.usage.flatMap { value in group.page == usage.page && value >= group.first ? group.positions.lowerBound + Int(value - group.first) : nil }.flatMap { index in
                        group.positions.contains(index) && (!isVariable || index < count) ? index : nil
                    }
                }
                return matches.first.flatMap { first in matches.last.map { last in (first, isVariable && last == usageCount - 1 ? count - 1 : last) } }
            }

            func holds(page: UInt16) -> Bool { usagePage == page || usages.contains { $0.page == page } }
        }

        fileprivate struct Layout: Hashable, Sendable {
            let type: HIDReportType
            let id: HIDReportID?
        }

        public let bytes: Data
        public let vendorID: UInt32?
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
        public let localizationCode: HIDDeviceLocalizationCode?
        public let product: String?
        public let manufacturer: String?
        public let modelNumber: String?
        public let serialNumber: String?
        public let uniqueID: String?
        public let fields: [Field]
        public let collections: [Collection]
        public let failure: Failure?
        package let hasCompleteInput: Bool
        private let coverage: [Layout: Int]
        private let sources: [Layout: Set<Int?>]
        private let declared: [HIDUsage]

        init(
            bytes: Data, vendorID: UInt32? = nil, productID: UInt32? = nil, usages: [HIDUsage] = [], usbInterfaceNumber: UInt8? = nil, standardType: Int? = nil, keyboardLayoutValue: Int? = nil,
            primaryUsage: HIDUsage? = nil, transport: HIDDeviceTransport? = nil, versionNumber: UInt64? = nil, locationID: UInt64? = nil, isBuiltIn: Bool? = nil,
            localizationCode: HIDDeviceLocalizationCode? = nil, product: String? = nil, manufacturer: String? = nil, modelNumber: String? = nil, serialNumber: String? = nil, uniqueID: String? = nil
        ) {
            var parser = Parser()
            parser.read(bytes.bytes)
            (self.bytes, self.vendorID, self.productID, self.usages, self.primaryUsage) = (bytes, vendorID, productID, usages, primaryUsage)
            (self.usbInterfaceNumber, self.standardType, self.keyboardLayoutValue) = (usbInterfaceNumber, standardType, keyboardLayoutValue)
            (self.transport, self.versionNumber, self.locationID, self.isBuiltIn) = (transport, versionNumber, locationID, isBuiltIn)
            (self.localizationCode, self.product, self.manufacturer) = (localizationCode, product, manufacturer)
            (self.modelNumber, self.serialNumber, self.uniqueID) = (modelNumber, serialNumber, uniqueID)
            fields = parser.fields
            collections = parser.collections
            failure = parser.failure
            coverage = parser.extents.filter { !parser.invalid.contains($0.key) }
            hasCompleteInput = parser.extents.keys.contains { $0.type == .input } && !parser.invalid.contains { $0.type == .input }
            sources = parser.sources
            declared = Array((usages + [primaryUsage].compactMap(\.self) + parser.collections.compactMap(\.usage)).uniqued())
        }

        public func ancestry(of field: Field) -> [Collection] {
            let innermost = field.collection.flatMap { collections.indices.contains($0) ? collections[$0] : nil }
            return innermost.map { sequence(first: $0) { [collections] child in child.parent.map { collections[$0] } }.reversed() } ?? []
        }

        public func payloadLength(_ type: HIDReportType, id: HIDReportID?) -> Int? { coverage[Layout(type: type, id: id)].map { bits in bits / 8 + (bits.isMultiple(of: 8) ? 0 : 1) } }

        public func wireLength(_ type: HIDReportType, id: HIDReportID?) -> Int? { payloadLength(type, id: id).map { $0 + (id == nil ? 0 : 1) } }

        var inputIDs: [HIDReportID?] { coverage.keys.filter { $0.type == .input }.map(\.id) }

        func application(of report: HIDReport) -> Int?? {
            let sources = self.sources[Layout(type: report.type, id: report.id)] ?? []
            return sources.count == 1 ? sources.first : nil
        }

        func require(_ report: HIDReport) throws(DeviceError) {
            let length = try DeviceError.require(wireLength(report.type, id: report.id), or: .unsupportedReport)
            try DeviceError.require(report.wireBytes.count == length, .malformed(report.wireBytes, offset: min(length, report.wireBytes.count)))
        }

        func supports(_ usage: HIDUsage) -> Bool { declared.contains { $0.page == usage.page && (usage.usage == nil || $0.usage == usage.usage) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.Descriptor {
    private struct Parser {
        struct Item {
            let offset: Int
            let tag: UInt8
            let width: Int
            let value: UInt32

            init?(_ bytes: borrowing RawSpan, at offset: Int) throws(Failure) {
                let prefix: UInt8? = offset < bytes.byteCount ? bytes.load(fromByteOffset: offset, as: UInt8.self) : nil
                switch prefix {
                case nil: return nil
                case let prefix?:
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
            }

            var signed: Int64 {
                switch width {
                case 1: Int64(Int8(truncatingIfNeeded: value))
                case 2: Int64(Int16(truncatingIfNeeded: value))
                default: Int64(Int32(bitPattern: value))
                }
            }

            func maximum(after minimum: Int64?) -> Int64 { (minimum ?? 0) < 0 ? signed : Int64(value) }

            func usage(on page: UInt16?) throws(Failure) -> (page: UInt16, value: UInt16) {
                (try require(width == 4 ? UInt16(value >> 16) : page, or: .invalidRange), UInt16(truncatingIfNeeded: value))
            }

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
                case 0x54:
                    let nibble = Int8(item.value & 0xF)
                    exponent = nibble > 7 ? nibble - 16 : nibble
                case 0x64: unit = item.value
                case 0x74: size = Int(item.value)
                case 0x84: reportID = try item.require(item.width == 1 && item.value != 0 ? HIDReportID(rawValue: UInt8(item.value)) : nil, or: .invalidID)
                case 0x94: count = Int(item.value)
                default: try item.require(false, .unsupported)
                }
            }
        }

        struct Locals {
            private static let ignored: Set<UInt8> = [0x38, 0x48, 0x58, 0x78, 0x88, 0x98]

            var entries: [Field.Usages] = []
            var minimum: (page: UInt16, value: UInt16, extended: Bool, offset: Int)?

            mutating func update(_ item: Item, page: UInt16?) throws(Failure) {
                switch item.tag {
                case 0x08:
                    let usage = try item.usage(on: page)
                    try append(usage.page, usage.value...usage.value, item)
                case 0x18:
                    let lower = try item.usage(on: page)
                    try item.require(minimum == nil, .invalidRange)
                    minimum = (lower.page, lower.value, item.width == 4, item.offset)
                case 0x28:
                    let upper = try item.usage(on: page)
                    let lower = try item.require(minimum.take(), or: .invalidRange)
                    try item.require(lower.page == upper.page && lower.extended == (item.width == 4) && lower.value <= upper.value, .invalidRange)
                    try append(upper.page, lower.value...upper.value, item)
                default: try item.require(Self.ignored.contains(item.tag), .unsupported)
                }
            }

            private mutating func append(_ page: UInt16, _ values: ClosedRange<UInt16>, _ item: Item) throws(Failure) {
                let start = entries.last?.positions.upperBound ?? 0
                let (end, overflow) = start.addingReportingOverflow(values.count)
                try item.require(!overflow, .overflow)
                entries.append(Field.Usages(page: page, first: values.lowerBound, positions: start..<end))
            }
        }

        var globals = Globals()
        var stack: [Globals] = []
        var locals = Locals()
        var parent: Int?
        var fields: [Field] = []
        var collections: [Collection] = []
        var roots: [Int] = []
        var extents: [Layout: Int] = [:]
        var sources: [Layout: Set<Int?>] = [:]
        var invalid: Set<Layout> = []
        var failure: Failure?
        var numbered: Bool?

        mutating func read(_ bytes: borrowing RawSpan) {
            var offset = 0
            do throws(Failure) {
                while let item = try Item(bytes, at: offset) {
                    try consume(item)
                    offset += 1 + item.width
                }
                try Failure.require(stack.isEmpty, Failure(offset: offset, cause: .unbalancedGlobals))
                try Failure.require(parent == nil, Failure(offset: offset, cause: .unbalancedCollections))
                try Failure.require(locals.minimum == nil && locals.entries.isEmpty, Failure(offset: offset, cause: .invalidRange))
            } catch {
                failure = failure ?? error
                invalid.formUnion(extents.keys)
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
                try Failure.require(locals.minimum == nil, Failure(offset: locals.minimum?.offset ?? item.offset, cause: .invalidRange))
                try main(item)
            }
        }

        private mutating func main(_ item: Item) throws(Failure) {
            switch item.tag {
            case 0xA0:
                try item.require(item.width == 1, .unbalancedCollections)
                let usage = locals.entries.first.map { HIDUsage(page: $0.page, usage: $0.first) } ?? globals.page.map { HIDUsage(page: $0, usage: nil) }
                let id = collections.count
                collections.append(Collection(id: id, parent: parent, usage: usage, type: UInt8(item.value)))
                roots.append(parent.map { roots[$0] } ?? id)
                parent = id
            case 0xC0: parent = collections[try item.require(item.width == 0 ? parent : nil, or: .unbalancedCollections)].parent
            case 0x80: try field(.input, item)
            case 0x90: try field(.output, item)
            case 0xB0: try field(.feature, item)
            default: try item.require(false, .unsupported)
            }
        }

        private mutating func field(_ type: HIDReportType, _ item: Item) throws(Failure) {
            let key = Layout(type: type, id: globals.reportID)
            try item.require(numbered == nil || numbered == (key.id != nil), .mixedNumbering)
            numbered = key.id != nil
            let start = extents[key] ?? 0
            let (width, productOverflow) = globals.size.multipliedReportingOverflow(by: globals.count)
            let (end, sumOverflow) = start.addingReportingOverflow(width)
            let logicalMaximum = globals.logicalMaximum?.maximum(after: globals.logicalMinimum)
            let physicalMaximum = globals.physicalMaximum?.maximum(after: globals.physicalMinimum)
            let cause: Failure.Cause? =
                switch (globals.logicalMinimum, logicalMaximum, globals.physicalMinimum, physicalMaximum) {
                case _ where productOverflow || sumOverflow: .overflow
                case _ where width == 0 || item.width == 0: .invalidExtent
                case (let lower?, let upper?, _, _) where upper < lower: .invalidRange
                case (_, _, let lower?, let upper?) where upper < lower: .invalidRange
                default: nil
                }
            let accepted: [Field] =
                cause != nil || invalid.contains(key)
                ? []
                : [
                    Field(
                        type: type, reportID: key.id, collection: parent, offset: start, size: globals.size, count: globals.count, logicalMinimum: globals.logicalMinimum,
                        logicalMaximum: logicalMaximum, physicalMinimum: globals.physicalMinimum, physicalMaximum: physicalMaximum, unit: globals.unit, unitExponent: globals.exponent,
                        flags: item.value, usagePage: globals.page, usages: locals.entries)
                ]
            failure = failure ?? cause.map { Failure(offset: item.offset, cause: $0) }
            invalid.formUnion(cause.map { _ in [key] } ?? [])
            fields.append(contentsOf: accepted)
            extents[key] = accepted.isEmpty ? extents[key] : end
            sources[key, default: []].formUnion(accepted.filter { !$0.isConstant }.map { $0.collection.map { roots[$0] } })
        }
    }
}
