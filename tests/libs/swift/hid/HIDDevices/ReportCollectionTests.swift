internal import CoreHID
internal import Foundation
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let numbered = device(0x1234, 0x5678, input: [0x11: 20])
private let unnumbered = device(0x1234, 0x5678, input: [nil: 2])
private let invalidCallbacks: [(status: Int32, type: HIDReportType?, rawID: UInt32, count: Int, capacity: Int, error: DeviceError)] = [
    (-17, .input, 0x11, 20, 20, .ioKit(-17)), (0, nil, 0x11, 20, 20, .inputLost), (0, .output, 0x11, 20, 20, .inputLost), (0, .feature, 0x11, 20, 20, .inputLost),
    (0, .input, 0x111, 20, 20, .inputLost), (0, .input, 0x11, -1, 20, .inputLost), (0, .input, 0x11, 20, 19, .inputLost)
]

private let ancestries: [(parents: [HIDDiscovery.ReportCollection.USBNode]?, number: UInt8?)] = [
    ([.interface(id: 1, number: 2)], 2), ([.service(parents: [.interface(id: 1, number: 0)]), .interface(id: 1, number: 0)], 0), (nil, nil), ([.device], nil),
    ([.interface(id: 1, number: 2), .interface(id: 2, number: 2)], nil), ([.interface(id: 1, number: 2), .service(parents: nil)], nil)
]

private func received(_ packet: String, rawID: UInt32 = 0x11, count: Int, capacity: Int = 64, on descriptor: HIDConnection.Descriptor = numbered) throws(DeviceError) -> HIDReport {
    let storage = wire(packet) + Data(repeating: 0xFF, count: 64)
    return try HIDDiscovery.ReportCollection.report(status: 0, type: .input, rawID: rawID, count: count, capacity: capacity, descriptor: descriptor) { count in storage.prefix(count) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ReportCollectionTests {
    @Test(arguments: [[], [HIDDiscovery.ReportCollection(vendorID: 0x046D)]]) func aCollectionNeedsAProductOrAUsage(collections: [HIDDiscovery.ReportCollection]) async {
        await #expect(throws: DeviceError.unsupportedReport) { try await HIDDiscovery(reportCollections: collections) }
    }

    @Test(arguments: ancestries) func aUSBInterfaceNumberNeedsOneInterfaceAlongEveryPath(parents: [HIDDiscovery.ReportCollection.USBNode]?, number: UInt8?) {
        #expect(HIDDiscovery.ReportCollection.USBNode.service(parents: parents).interfaceNumber == number)
    }

    @Test(arguments: invalidCallbacks) func invalidCallbackMetadataIsRefusedBeforeABorrowedByteIsRead(
        status: Int32, type: HIDReportType?, rawID: UInt32, count: Int, capacity: Int, error: DeviceError
    ) {
        #expect(throws: error) {
            try HIDDiscovery.ReportCollection.report(status: status, type: type, rawID: rawID, count: count, capacity: capacity, descriptor: numbered) { _ in
                Issue.record("Borrowed storage was read")
                return Data()
            }
        }
    }

    @Test func aCallbackCopiesItsOwnSpanAndKeepsAGenuineLeadingZero() throws {
        let report = try received("11 11 02 @20", count: 20)
        #expect(report.id?.rawValue == 0x11)
        #expect(Data(report.payload) == wire("11 02 @19"))
        let raw = try received("00 02 03 04", rawID: 0, count: 2, on: unnumbered)
        #expect(raw.id == nil)
        #expect(Data(raw.payload) == wire("00 02"))
    }

    @Test(arguments: [(0, 64), (7, 7), (7, 20), (7, 64), (19, 64)]) func aShortCallbackNeverReachesTheDeclaredLength(count: Int, capacity: Int) {
        let packet = "11 FF 0F 28 01 02 03 04 05 @20"
        #expect(throws: DeviceError.malformed(wire(packet).prefix(count), offset: count)) { try received(packet, count: count, capacity: capacity) }
    }

    @Test func aPacketOfAnotherReportKeepsItsBytesWithTheFailure() {
        #expect(throws: DeviceError.malformed(wire("10 02 A5 @20"), offset: 0)) { try received("10 02 A5 @20", count: 20) }
    }
}
