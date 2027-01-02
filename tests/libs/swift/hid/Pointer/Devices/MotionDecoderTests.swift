internal import CoreHID
internal import CustomDump
internal import Foundation
internal import Tagged
internal import Testing

@testable internal import HIDDevices
@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let mouse = Data(
    HIDConnection.Descriptor.Tag.group(
        .genericDesktop(.mouse), as: .application,
        [
            [0x85, 0x01, 0x05, 0x09, 0x19, 0x01, 0x29, 0x08, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02],
            [0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x16, 0x01, 0x80, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x02, 0x81, 0x06],
            [0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06, 0x05, 0x0C, 0x0A, 0x38, 0x02, 0x81, 0x06],
            [0x85, 0x02, 0x05, 0x01, 0x09, 0x30, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06, 0x06, 0x00, 0xFF, 0x09, 0x01, 0x81, 0x02]
        ]))

private let vendor = HIDConnection.Descriptor(bytes: Data([6, 0x43, 0xFF, 0x0A, 2, 2, 0xA1, 1, 0x85, 0x11, 0x75, 8, 0x95, 19, 0x81, 2, 0x91, 2, 0xC0]), .init(vendorID: 0x046D))

private func element(_ usage: HIDUsage, isRelative: Bool? = true) -> HIDConnection.Element { HIDConnection.Element(type: .input, usage: usage, reportSize: 8, isRelative: isRelative) }

private func value(_ element: HIDConnection.Element, _ count: Int128?, at milliseconds: Int) -> HIDConnection.Value {
    HIDConnection.Value(id: element.id, bytes: Data(), timestamp: .coreHID(SuspendingClock().systemEpoch + .milliseconds(milliseconds)), integerValue: count)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MotionDecoderTests {
    // --- [REPORTS]

    @Test func aPacketYieldsItsSignedCountsInOneSample() throws {
        var decoder = try MotionDecoder(.init(bytes: mouse))
        let packet = Data([1, 1, 0xFF, 0xFF, 2, 1, 0xFE, 3])
        let report = try HIDReport(type: .input, id: HIDReportID(rawValue: 1), wireBytes: packet)
        let event = HIDConnection.Event.Input.report(report, timestamp: .ioKit(24_000_000, .init(numerator: 125, denominator: 3)), decoded: nil)
        let sample = try #require(try decoder.decode(event).first)
        expectNoDifference(sample.pointer, [-1, 258])
        expectNoDifference(sample.wheel, [3, -2])
        #expect(sample.timestamp == .seconds(1))
        #expect(sample.report?.wireBytes == packet)
    }

    @Test func aPacketOfButtonsAloneYieldsNothingAndVendorDataWithholdsTheReport() throws {
        var decoder = try MotionDecoder(.init(bytes: mouse))
        let received = try [Data([1, 1, 0, 0, 0, 0, 0, 0]), Data([2, 5, 0x7F])].map { bytes in
            let report = try HIDReport(type: .input, id: bytes.first.flatMap(HIDReportID.init(rawValue:)), wireBytes: bytes)
            return HIDConnection.Event.Input.report(report, timestamp: .coreHID(.now), decoded: nil)
        }
        let samples = try received.map { event in try decoder.decode(event) }
        expectNoDifference(samples.map(\.count), [0, 1])
        expectNoDifference(samples[1].map(\.pointer), [[5, 0]])
        #expect(samples[1][0].report == nil)
    }

    @Test func theButtonsOfAPointerAreTheUsagesItDeclares() {
        expectNoDifference(MouseButton.reported(by: [.init(bytes: mouse)]).map(\.rawValue), Array(0..<8))
        expectNoDifference(MouseButton.reported(by: []), MouseButton.standard)
    }

    @Test(arguments: [false, nil]) func aDescriptorWithoutRelativeMotionIsRefused(relative: Bool?) {
        #expect(throws: DeviceError.unsupportedReport) { try MotionDecoder(.init(bytes: Data()), elements: [element(.genericDesktop(.x), isRelative: relative)]) }
    }

    // --- [ELEMENTS]

    @Test func elementsFillOnlyTheAxesNoNumberedReportCarries() throws {
        let (wheel, pan) = (element(.genericDesktop(.wheel)), element(.consumer(.acPan)))
        let covered = try MotionDecoder(.init(bytes: mouse), elements: [wheel, pan])
        expectNoDifference(covered.selection(capacity: 4).elements, [])
        let first = try #require(HIDReportID(rawValue: 1))
        let second = try #require(HIDReportID(rawValue: 2))
        expectNoDifference(covered.selection(capacity: 4).reportIDs, [first...first, second...second])
        let bare = try MotionDecoder(.init(bytes: Data()), elements: [wheel, pan])
        expectNoDifference(Set(bare.selection(capacity: 4).elements), [wheel.id, pan.id])
        expectNoDifference(bare.usages, [.genericDesktop(.wheel), .consumer(.acPan)])
    }

    @Test(arguments: [HIDPP.Wheel.Layout.vertical, .twoAxis]) func wheelNotificationsKeepTheirSignAndReport(layout: HIDPP.Wheel.Layout) throws {
        var decoder = try MotionDecoder(vendor)
        let target = HIDConnection.Target(endpoint: Tagged<HIDConnection, UUID>(UUID()))
        let packets = [Data([0x11, 0xFF, 15, 0, 0x13, 0, 120, 0xFF, 0xFE]), Data([0x11, 0xFF, 15, 0, 0x1F, 0xFF, 0xFE, 0, 3])].map { $0 + Data(count: 11) }
        let samples = try packets.flatMap { packet in
            let report = try HIDReport(type: .input, id: HIDReportID(rawValue: 0x11), wireBytes: packet)
            let notice = HIDPP.Event(target: target, address: 0xFF, kind: .wheel(.init(report: report, layout: layout)))
            return try decoder.decode(.report(report, timestamp: .coreHID(.now), decoded: notice))
        }
        expectNoDifference(samples.map(\.wheel), layout == .twoAxis ? [[-2, 120], [3, -2]] : [[0, 120], [0, -2]])
        expectNoDifference(samples.compactMap { $0.report?.wireBytes }, packets)
    }

    @Test func vendorNotificationsAndNativeAxesShareOneSelection() throws {
        let wheel = element(.genericDesktop(.wheel))
        let selection = try MotionDecoder(vendor, elements: [wheel]).selection(capacity: 2)
        expectNoDifference(selection.reportIDs, [HIDReportID.allReports])
        expectNoDifference(selection.elements, [wheel.id])
    }

    @Test func anAxisOnAnotherReportRemainsObservable() throws {
        let other = HIDConnection.Element(type: .input, usage: .genericDesktop(.x), reportID: HIDReportID(rawValue: 3), reportSize: 8, isRelative: true)
        let decoder = try MotionDecoder(.init(bytes: mouse), elements: [other, other])
        expectNoDifference(decoder.selection(capacity: 1).elements, [other.id])
    }

    @Test func repeatedFieldsKeepTheirPositionsWithoutExpandingTheReportCount() throws {
        let descriptor = HIDConnection.Descriptor(bytes: Data([5, 1, 9, 0x30, 9, 0x31, 9, 0x30, 0x75, 8, 0x97, 0xFF, 0xFF, 0xFF, 0xFF, 0x81, 6]))
        let field = try #require(descriptor.fields.first)
        expectNoDifference(field.positions(of: .genericDesktop(.x)), [0..<1, 2..<Int(UInt32.max)])
        expectNoDifference(try MotionDecoder(descriptor).usages, [.genericDesktop(.x), .genericDesktop(.y)])
    }

    @Test func updatesOfOneInstantFormOneSample() throws {
        let (x, y) = (element(.genericDesktop(.x)), element(.genericDesktop(.y)))
        var decoder = try MotionDecoder(.init(bytes: Data()), elements: [x, y])
        let event = HIDConnection.Event.Input.elements([value(x, 3, at: 1), value(y, -4, at: 1), value(x, 0, at: 2), value(y, 9, at: 3)])
        let samples = try decoder.decode(event)
        expectNoDifference(samples.map(\.pointer), [[3, -4], [0, 9]])
        expectNoDifference(samples.map(\.timestamp), [.milliseconds(1), .milliseconds(3)])
    }

    @Test func aMotionValueWithoutAnIntegerIsRefused() throws {
        let x = element(.genericDesktop(.x))
        var decoder = try MotionDecoder(.init(bytes: Data()), elements: [x])
        let event = HIDConnection.Event.Input.elements([value(x, nil, at: 1)])
        #expect(throws: DeviceError.unsupportedReport) { try decoder.decode(event) }
    }

    // --- [AXES]

    @Test func absoluteReportsKeepSeparateOriginsForEachReportAndCollection() throws {
        let bytes = [UInt8(1), 2].flatMap { id in HIDConnection.Descriptor.Tag.group(.genericDesktop(.joystick), as: .application, [[0x85, id, 0x09, 0x32, 0x75, 8, 0x95, 1, 0x81, 2]]) }
        let layout = HIDConnection.Descriptor(bytes: Data(bytes))
        let z = HIDUsage.genericDesktop(.z)
        var decoder = try MotionDecoder(layout, axes: [z], includesAbsolute: true)
        var right = try MotionDecoder(layout, axes: [z], includesAbsolute: true, collection: 1)
        let inputs = [(UInt8(1), UInt8(4)), (2, 100), (1, 9), (2, 78)].map { id, count in
            HIDConnection.Event.Input.report(HIDReport(type: .input, id: HIDReportID(rawValue: id), payload: Data([count])), timestamp: .coreHID(.now), decoded: nil)
        }
        expectNoDifference(try inputs.flatMap { try decoder.decode($0) }.map(\.deltas), [[z: 5], [z: -22]])
        expectNoDifference(try inputs.flatMap { try right.decode($0) }.map(\.deltas), [[z: -22]])
        let second = try #require(HIDReportID(rawValue: 2))
        let selected = try MotionDecoder(layout, axes: [z], includesAbsolute: true, reportIDs: [second])
        expectNoDifference(selected.selection(capacity: 1).reportIDs, [second...second])
    }

    @Test func anAbsoluteAxisReportsItsChangeWhileARelativeOneReportsItsCount() throws {
        let (stick, dial) = (element(.genericDesktop(.rx), isRelative: false), element(.genericDesktop(.dial)))
        var decoder = try MotionDecoder(.init(bytes: Data()), elements: [stick, dial], axes: MotionDecoder.controller, includesAbsolute: true)
        let received: [HIDConnection.Event.Input] = [.elements([value(stick, 100, at: 1), value(dial, 2, at: 1)]), .elements([value(stick, 90, at: 2), value(dial, 2, at: 2)])]
        let samples = try received.map { event in try decoder.decode(event) }
        expectNoDifference(samples.map { $0.map(\.deltas) }, [[[.genericDesktop(.dial): 2]], [[.genericDesktop(.rx): -10, .genericDesktop(.dial): 2]]])
    }

    @Test func anOverflowInALaterDeltaLeavesTheBaselineUntouched() throws {
        let stick = element(.genericDesktop(.x), isRelative: false)
        var decoder = try MotionDecoder(.init(bytes: Data()), elements: [stick], includesAbsolute: true)
        let received: [HIDConnection.Event.Input] = [
            .elements([value(stick, 1, at: 1)]), .elements([value(stick, 2, at: 2), value(stick, Int128(Int64.min), at: 3)]), .elements([value(stick, 5, at: 4)])
        ]
        #expect(try decoder.decode(received[0]).isEmpty)
        #expect(throws: DeviceError.unsupportedReport) { try decoder.decode(received[1]) }
        expectNoDifference(try decoder.decode(received[2]).map(\.pointer), [[4, 0]])
    }

    @Test func simultaneousCountsCannotWrapIntoMotionInTheOppositeDirection() throws {
        let dial = element(.genericDesktop(.dial))
        var decoder = try MotionDecoder(.init(bytes: Data()), elements: [dial], axes: MotionDecoder.controller)
        let event = HIDConnection.Event.Input.elements([value(dial, Int128(Int64.max), at: 1), value(dial, 1, at: 1)])
        #expect(throws: DeviceError.unsupportedReport) { try decoder.decode(event) }
    }

    @Test func anAbsoluteAxisIsLeftOutUnlessTheCallerAsksForIt() {
        let stick = element(.genericDesktop(.rx), isRelative: false)
        #expect(throws: DeviceError.unsupportedReport) { try MotionDecoder(.init(bytes: Data()), elements: [stick], axes: MotionDecoder.controller) }
    }
}
