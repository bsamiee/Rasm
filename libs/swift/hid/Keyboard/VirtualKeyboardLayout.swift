internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices

// --- [TYPES] ---------------------------------------------------------------------------

struct VirtualKeyboardLayout: Sendable {
    private static let leds = HIDUsage.LEDUsage.numLock.rawValue...HIDUsage.LEDUsage.kana.rawValue

    static let ledMask: UInt8 = (1 << leds.count) - 1
    static let capsLock: UInt8 = 1 << (HIDUsage.LEDUsage.capsLock.rawValue - leds.lowerBound)

    let descriptor: Data
    let ledID: HIDReportID
    let neutral: [HIDReport]

    private let controls: [HIDUsage: (id: HIDReportID, bit: Int)]

    init(_ usages: Set<HIDUsage>) throws(DeviceError) {
        try DeviceError.require(!usages.isEmpty && usages.allSatisfy(\.isKey), .unsupportedReport)
        let pages = Dictionary(grouping: usages, by: \.page).mapValues { usages in usages.compactMap(\.usage).sorted() }.sorted { first, second in first.key < second.key }
        let ids = try (1...pages.count + 1).map { id throws(DeviceError) in try DeviceError.require(UInt8(exactly: id).flatMap(HIDReportID.init(rawValue:)), or: .unsupportedReport) }
        let collections = zip(ids, pages + [(key: HIDUsage.LEDUsage.page, value: Array(Self.leds))]).map { id, page in Self.collection(of: page.value, on: page.key, id: id) }
        let located: [[(HIDUsage, (id: HIDReportID, bit: Int))]] = zip(ids, pages).map { id, page in
            page.value.enumerated().map { bit, usage in (HIDUsage(page: page.key, usage: usage), (id: id, bit: bit)) }
        }
        ledID = ids[pages.count]
        descriptor = Data(collections.joined())
        neutral = zip(ids, pages).map { id, page in HIDReport(type: .input, id: id, payload: Data(count: (page.value.count + 7) / 8)) }
        controls = Dictionary(uniqueKeysWithValues: located.joined())
    }

    func reports(applying changes: [KeyboardReport.Change], after committed: [HIDReport]) throws(DeviceError) -> [HIDReport] {
        var payloads = Dictionary(uniqueKeysWithValues: committed.map { report in (report.id, Data(report.payload)) })
        return try changes.map { change throws(DeviceError) in
            let (usage, isDown) =
                switch change {
                case .pressed(let usage): (usage.canonical, true)
                case .released(let usage): (usage.canonical, false)
                }
            let (id, bit) = try DeviceError.require(controls[usage], or: .unsupportedReport)
            let mask: UInt8 = 1 << (bit % 8)
            var payload = payloads[id, default: Data()]
            payload[bit / 8] = isDown ? payload[bit / 8] | mask : payload[bit / 8] & ~mask
            payloads[id] = payload
            return HIDReport(type: .input, id: id, payload: payload)
        }
    }

    private static func collection(of usages: [UInt16], on page: UInt16, id: HIDReportID) -> [UInt8] {
        func item(_ tag: UInt8, _ value: UInt16) -> [UInt8] { [tag | 2, UInt8(truncatingIfNeeded: value), UInt8(value >> 8)] }
        let main: UInt8 = page == HIDUsage.LEDUsage.page ? 0x91 : 0x81
        let application: (page: UInt16, usage: UInt16) =
            switch page {
            case HIDUsage.KeyboardOrKeypadUsage.page, HIDUsage.LEDUsage.page: (HIDUsage.GenericDesktopUsage.page, HIDUsage.GenericDesktopUsage.keyboard.rawValue)
            case HIDUsage.GenericDesktopUsage.page: (page, HIDUsage.GenericDesktopUsage.systemControl.rawValue)
            case HIDUsage.ConsumerUsage.page: (page, HIDUsage.ConsumerUsage.consumerControl.rawValue)
            default: (page, 1)
            }
        let padding = UInt8(-usages.count & 7)
        let items: [[UInt8]] = [
            item(0x04, application.page), item(0x08, application.usage), [0xA1, 1, 0x85, id.rawValue], item(0x04, page), [0x15, 0, 0x25, 1, 0x75, 1], item(0x94, UInt16(usages.count)),
            usages.flatMap { usage in item(0x08, usage) }, [main, 2], padding == 0 ? [] : [0x95, padding, main, 3], [0xC0]
        ]
        return items.flatMap(\.self)
    }
}
