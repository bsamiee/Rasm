private import Algorithms
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices

// --- [TYPES] ---------------------------------------------------------------------------

struct VirtualKeyboardLayout: Sendable {
    struct Page: Sendable {
        let id: HIDReportID
        let number: UInt16
        let modifiers: [UInt16]
        let keys: [UInt16]
        let selectors: [HIDUsage: Int]

        var width: Int { Int.bitWidth - keys.count.leadingZeroBitCount }
        var length: Int { modifiers.count + keys.count * width }

        init(id: HIDReportID, number: UInt16, usages: [HIDUsage]) {
            let sorted = usages.compactMap(\.usage).sorted()
            (self.id, self.number) = (id, number)
            (keys, modifiers) = sorted.partitioned { usage in number == HIDUsage.KeyboardOrKeypadUsage.page && Modifier.flags(for: HIDUsage(page: number, usage: usage)) != nil }
            selectors = Dictionary(uniqueKeysWithValues: keys.enumerated().map { index, key in (HIDUsage(page: number, usage: key), index + 1) })
        }

        func report(holding held: Set<HIDUsage>) -> HIDReport {
            var bytes = Data(count: (length + 7) / 8)
            modifiers.enumerated().forEach { offset, key in bytes[0] |= held.contains(HIDUsage(page: number, usage: key)) ? 1 << offset : 0 }
            held.compactMap { selectors[$0] }.sorted().enumerated().forEach { slot, value in
                let offset = modifiers.count + slot * width
                let shifted = value << (offset % 8)
                (0..<((offset % 8 + width + 7) / 8)).forEach { byte in bytes[offset / 8 + byte] |= UInt8(truncatingIfNeeded: shifted >> (8 * byte)) }
            }
            return HIDReport(type: .input, id: id, payload: bytes)
        }
    }

    private static let leds = HIDUsage.LEDUsage.numLock.rawValue...HIDUsage.LEDUsage.kana.rawValue

    static let ledMask: UInt8 = (1 << leds.count) - 1
    static let capsLock: UInt8 = 1 << (HIDUsage.LEDUsage.capsLock.rawValue - leds.lowerBound)

    let descriptor: Data
    let ledID: HIDReportID
    let neutral: [HIDReport]
    let pages: [UInt16: Page]

    init(_ usages: Set<HIDUsage>) throws(DeviceError) {
        try DeviceError.require(!usages.isEmpty && usages.allSatisfy(\.isKey), .unsupportedReport)
        let groups = Dictionary(grouping: usages, by: \.page).sorted { first, second in first.key < second.key }
        let ids = try (1...groups.count + 1).map { id throws(DeviceError) in try DeviceError.require(UInt8(exactly: id).flatMap(HIDReportID.init(rawValue:)), or: .unsupportedReport) }
        let inputs = zip(ids, groups).map { id, group in Page(id: id, number: group.key, usages: group.value) }
        let output = ids[groups.count]
        let keyboard = HIDUsage.KeyboardOrKeypadUsage.page
        let applications = inputs.map { page in Self.collection(on: page.number, input: page, leds: page.number == keyboard ? output : nil) }
        let separate = groups.contains { $0.key == keyboard } ? [] : Self.collection(on: keyboard, input: nil, leds: output)
        descriptor = Data(applications.flatMap(\.self) + separate)
        ledID = output
        neutral = inputs.map { $0.report(holding: []) }
        pages = Dictionary(uniqueKeysWithValues: inputs.map { ($0.number, $0) })
    }

    private static func collection(on page: UInt16, input: Page?, leds: HIDReportID?) -> [UInt8] {
        func item(_ tag: UInt8, _ value: UInt16) -> [UInt8] { [tag | 2, UInt8(truncatingIfNeeded: value), UInt8(value >> 8)] }
        func padding(_ bits: Int, main: UInt8) -> [UInt8] { bits.isMultiple(of: 8) ? [] : [0x75, 1, 0x95, UInt8(-bits & 7), main, 3] }
        func variables(_ usages: [UInt16], main: UInt8) -> [UInt8] {
            let header: [UInt8] = [0x15, 0, 0x25, 1, 0x75, 1, 0x95, UInt8(usages.count)]
            return usages.isEmpty ? [] : header + usages.flatMap { item(0x08, $0) } + [main, 2]
        }
        let application: (page: UInt16, usage: UInt16) =
            switch page {
            case HIDUsage.KeyboardOrKeypadUsage.page: (HIDUsage.GenericDesktopUsage.page, HIDUsage.GenericDesktopUsage.keyboard.rawValue)
            case HIDUsage.GenericDesktopUsage.page: (page, HIDUsage.GenericDesktopUsage.systemControl.rawValue)
            case HIDUsage.ConsumerUsage.page: (page, HIDUsage.ConsumerUsage.consumerControl.rawValue)
            default: (page, 1)
            }
        let fields = input.map { input -> [UInt8] in
            let count = UInt16(input.keys.count)
            let array: [[UInt8]] = [[0x15, 0], item(0x24, count), [0x75, UInt8(input.width)], item(0x94, count), item(0x08, 0), input.keys.flatMap { item(0x08, $0) }, [0x81, 0]]
            let items: [[UInt8]] = [[0x85, input.id.rawValue], item(0x04, page), variables(input.modifiers, main: 0x81), count == 0 ? [] : array.flatMap(\.self), padding(input.length, main: 0x81)]
            return items.flatMap(\.self)
        }
        let output = leds.map { id -> [UInt8] in
            let items: [[UInt8]] = [[0x85, id.rawValue], item(0x04, HIDUsage.LEDUsage.page), variables(Array(Self.leds), main: 0x91), padding(Self.leds.count, main: 0x91)]
            return items.flatMap(\.self)
        }
        let collection: [[UInt8]] = [item(0x04, application.page), item(0x08, application.usage), [0xA1, 1], fields ?? [], output ?? [], [0xC0]]
        return collection.flatMap(\.self)
    }
}
