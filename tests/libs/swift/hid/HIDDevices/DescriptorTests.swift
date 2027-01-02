internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

let keyboardDescriptor = Data([
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x05, 0x09, 0x09, 0x01, 0xA1, 0x02, 0x85, 0x02, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x03, 0x19, 0x01, 0x29, 0x03, 0x81, 0x02, 0x75, 0x05, 0x95, 0x01,
    0x81, 0x01, 0xC0, 0xA4, 0x09, 0x01, 0xA1, 0x02, 0x85, 0x04, 0x05, 0x01, 0x09, 0x30, 0x15, 0x81, 0x25, 0x7F, 0x35, 0xF6, 0x45, 0x0A, 0x55, 0x0E, 0x65, 0x11, 0x75, 0x08, 0x95, 0x01, 0x81, 0x46,
    0xC0, 0xB4, 0x05, 0x08, 0x09, 0x02, 0x75, 0x01, 0x95, 0x02, 0x91, 0x02, 0x75, 0x06, 0x95, 0x01, 0x91, 0x01, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x25, 0x65, 0x75, 0x08, 0x95, 0x06, 0x81, 0x00, 0xC0
])

let truncatedKeyboard = Data(keyboardDescriptor.prefix(92)) + Data([0x96, 0x06])

private let malformedItems: [(items: String, offset: Int, cause: HIDConnection.Descriptor.Failure.Cause)] = [
    ("85 00", 0, .invalidID), ("86 01 01", 0, .invalidID), ("75 08 95 01 81 02 85 02 91 02", 8, .mixedNumbering), ("B4", 0, .unbalancedGlobals), ("A4 75 01", 3, .unbalancedGlobals),
    ("C0", 0, .unbalancedCollections), ("A1 01", 2, .unbalancedCollections), ("05 07 19 06 29 05", 4, .invalidRange), ("05 07 19 06 81 02", 2, .invalidRange),
    ("1B 01 00 07 00 2B 02 00 08 00", 5, .invalidRange), ("75 08 95 01 15 05 25 04 81 02", 8, .invalidRange), ("75 00 95 01 81 02", 4, .invalidExtent), ("75 08 96 34", 2, .truncated),
    ("FE 03 01 02", 0, .unsupported), ("77 FF FF FF FF 97 FF FF FF FF 81 02", 10, .overflow)
]

private let damagedReports: [(items: String, offset: Int, cause: HIDConnection.Descriptor.Failure.Cause, first: Int?)] = [
    ("05 07 85 01 75 08 95 01 09 04 81 02 85 02 FE 01 7F 00 85 01 09 05 81 02", 14, .unsupported, nil),
    ("05 07 85 01 75 08 95 01 09 04 81 02 85 02 95 00 81 02 85 01 95 01 09 05 81 02", 16, .invalidExtent, 3)
]

private let packedFields: [(items: String, report: String, value: Int64?)] = [
    ("75 04 95 01 81 01 16 00 F8 26 FF 07 75 0C 81 02", "F0 FF", -1), ("75 04 95 01 81 01 15 00 26 FF 0F 75 0C 81 02", "F0 FF", 4_095), ("75 04 95 01 81 01 15 00 26 FF 0F 75 0C 81 02", "F0", nil),
    ("15 00 25 01 75 41 95 01 81 02", "FF FF FF FF FF FF FF FF 00", nil)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct DescriptorTests {
    @Test func globalsResumeAtThePayloadBitOfEachDirectionAndReport() throws {
        let descriptor = HIDConnection.Descriptor(bytes: keyboardDescriptor)
        let fields = descriptor.fields
        let layout = fields.map { field in [Int(field.reportID?.rawValue ?? 0), field.offset, field.size, field.count, field.usageCount, Int(field.flags.rawValue)] }
        #expect(descriptor.failure == nil)
        expectNoDifference(fields.map(\.type), [.input, .input, .input, .output, .output, .input])
        expectNoDifference(layout, [[2, 0, 1, 3, 3, 2], [2, 3, 5, 1, 0, 1], [4, 0, 8, 1, 1, 0x46], [2, 0, 1, 2, 1, 2], [2, 2, 6, 1, 0, 1], [2, 8, 8, 6, 102, 0]])
        let (two, four) = (HIDReportID(rawValue: 2), HIDReportID(rawValue: 4))
        #expect(descriptor.payloadLength(.input, id: two) == 7)
        let lengths = [(HIDReportType.input, two), (.input, four), (.output, two), (.output, four), (.input, nil)].map { type, id in descriptor.wireLength(type, id: id) }
        expectNoDifference(lengths, [8, 2, 2, nil, nil])
        let axis = fields[2]
        expectNoDifference([axis.logicalMinimum, axis.logicalMaximum, axis.physicalMinimum, axis.physicalMaximum], [-127, 127, -10, 10])
        #expect(axis.unit == 0x11)
        #expect(axis.unitExponent == -2)
        #expect(axis.isRelative)
        #expect(axis.hasNullState)
        #expect(fields[3].unit == nil)
        #expect(fields[3].logicalMaximum == 1)
    }

    @Test func resolutionMultipliersApplyOnlyWithinTheirLogicalCollection() throws {
        let bytes = wire("05 01 09 01 A1 02 09 48 15 00 25 0F 35 01 45 10 75 08 95 01 B1 02 09 38 81 06 C0 09 30 81 06")
        let descriptor = HIDConnection.Descriptor(bytes: bytes)
        let value = HIDReport(type: .feature, id: nil, payload: Data([7]))
        #expect(try descriptor.resolutionMultiplier(for: descriptor.fields[1], reports: [value]) == 8)
        #expect(try descriptor.resolutionMultiplier(for: descriptor.fields[2], reports: [value]) == 1)
        #expect(throws: DeviceError.unanswered) { try descriptor.resolutionMultiplier(for: descriptor.fields[1], reports: []) }
    }

    @Test func siblingCollectionsOfTheSameUsageRetainDifferentAncestry() {
        let descriptor = HIDConnection.Descriptor(bytes: keyboardDescriptor)
        let button = HIDUsage(page: 9, usage: 1)
        expectNoDifference(
            descriptor.collections,
            [
                .init(id: 0, parent: nil, usage: .genericDesktop(.keyboard), type: .known(.application)), .init(id: 1, parent: 0, usage: button, type: .known(.logical)),
                .init(id: 2, parent: 0, usage: button, type: .known(.logical))
            ])
        expectNoDifference(descriptor.fields.map { field in descriptor.ancestry(of: field).map(\.id) }, [[0, 1], [0, 1], [0, 2], [0], [0], [0]])
    }

    @Test func variablesRepeatTheirLastUsageWhileArraysKeepTheirWholeSelectorDomain() {
        let fields = HIDConnection.Descriptor(bytes: keyboardDescriptor).fields
        let (buttons, leds, keys, capsLock) = (fields[0], fields[3], fields[5], HIDUsage.led(.capsLock))
        expectNoDifference((-1...3).map(buttons.usage(at:)), [nil, .init(page: 9, usage: 1), .init(page: 9, usage: 2), .init(page: 9, usage: 3), nil])
        expectNoDifference((0...2).map(leds.usage(at:)), [capsLock, capsLock, nil])
        expectNoDifference(leds.positions(of: capsLock), [0..<2])
        #expect(leds.positions(of: .led(nil)).isEmpty)
        expectNoDifference([0, 4, 101, 102].map(keys.usage(at:)), [.init(page: 7, usage: 0), .keyboardOrKeypad(.keyboardA), .init(page: 7, usage: 101), nil])
    }

    @Test func extendedUsagesKeepTheirPagesAndUnsignedMaximaAcrossANonzeroDataIndex() throws {
        let descriptor = HIDConnection.Descriptor(bytes: wire("FF 05 07 09 04 0B 30 00 01 00 15 00 25 FF 75 09 95 02 B1 02").dropFirst())
        let field = try #require(descriptor.fields.first)
        #expect(descriptor.failure == nil)
        #expect(field.logicalMaximum == 255)
        expectNoDifference((0...1).map(field.usage(at:)), [.keyboardOrKeypad(.keyboardA), .genericDesktop(.x)])
        #expect(descriptor.wireLength(.feature, id: nil) == 3)
    }

    @Test(arguments: packedFields) func aFieldAcrossBytesTakesItsSignFromItsLogicalMinimumAndNeverTruncates(items: String, report: String, value: Int64?) throws {
        let field = try #require(HIDConnection.Descriptor(bytes: wire(items)).fields.last)
        expectNoDifference(try field.value(at: 0, in: HIDReport(type: .input, id: nil, wireBytes: wire(report))), value)
    }

    @Test(arguments: malformedItems) func anIncompleteItemIdentifiesItsOriginalByteAndWithdrawsTheLayout(items: String, offset: Int, cause: HIDConnection.Descriptor.Failure.Cause) {
        let descriptor = HIDConnection.Descriptor(bytes: wire(items))
        expectNoDifference(descriptor.failure, HIDConnection.Descriptor.Failure(offset: offset, cause: cause))
        #expect(descriptor.bytes == wire(items))
        #expect(descriptor.wireLength(.input, id: nil) == nil)
    }

    @Test(arguments: damagedReports) func onlyADamagedReportWhoseExtentIsKnownLeavesItsNeighborReadable(items: String, offset: Int, cause: HIDConnection.Descriptor.Failure.Cause, first: Int?) {
        let descriptor = HIDConnection.Descriptor(bytes: wire(items))
        expectNoDifference(descriptor.failure, HIDConnection.Descriptor.Failure(offset: offset, cause: cause))
        #expect(descriptor.wireLength(.input, id: HIDReportID(rawValue: 1)) == first)
        #expect(descriptor.wireLength(.input, id: HIDReportID(rawValue: 2)) == nil)
    }

    @Test func aPageOnlyUsageMatchesAnySecondaryUsageOfThatPage() {
        let descriptor = HIDConnection.Descriptor(bytes: Data(), .init(usages: [.init(page: 0xFF43, usage: 0x0202)], primaryUsage: .genericDesktop(.mouse)))
        let usages: [HIDUsage] = [.genericDesktop(.mouse), .init(page: 0xFF43, usage: nil), .init(page: 0xFF43, usage: 0x0202), .init(page: 0xFF43, usage: 1)]
        expectNoDifference(usages.map(descriptor.supports), [true, true, true, false])
    }
}
