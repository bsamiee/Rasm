private import Algorithms
internal import CoreHID
private import Encoding
internal import Foundation
internal import HIDDevices

// --- [TYPES] ---------------------------------------------------------------------------

struct VirtualKeyboardLayout: Sendable {
    struct Change: Sendable {
        let id: HIDReportID
        let byte: Int
        let mask: UInt8
        let isDown: Bool

        func applying(to report: HIDReport) throws(DeviceError) -> HIDReport {
            var bytes = report.wireBytes
            let index = report.payload.startIndex + byte
            bytes[index] = isDown ? bytes[index] | mask : bytes[index] & ~mask
            return try HIDReport(type: .input, id: id, wireBytes: bytes)
        }
    }

    private static let leds = HIDUsage.LEDUsage.numLock.rawValue...HIDUsage.LEDUsage.kana.rawValue
    static let ledMask: UInt8 = (1 << leds.count) - 1
    static let capsLock: UInt8 = 1 << (HIDUsage.LEDUsage.capsLock.rawValue - leds.lowerBound)

    let descriptor: Data
    let ledID: HIDReportID
    let neutral: [HIDReport]
    private let controls: [HIDUsage: (id: HIDReportID, byte: Int, mask: UInt8)]

    init(_ usages: Set<HIDUsage>) throws(DeviceError) {
        try DeviceError.require(!usages.isEmpty && usages.allSatisfy(\.isKey), .unsupportedReport)
        let pages = Dictionary(grouping: usages, by: \.page).sorted(using: KeyPathComparator(\.key))
        let groups = pages.flatMap { page, usages -> [(page: UInt16, keys: [UInt16], isKeyboard: Bool)] in
            let (ordinary, modifiers) = usages.partitioned { Modifier.flags(for: $0) != nil }
            let flags = modifiers.compactMap(\.usage).sorted()
            let keys = ordinary.compactMap(\.usage).sorted()
            return switch page {
            case HIDUsage.KeyboardOrKeypadUsage.page: [(page, flags + keys, true)]
            default: [(page: page, keys: flags, isKeyboard: true), (page: page, keys: keys, isKeyboard: false)].filter { !$0.keys.isEmpty }
            }
        }
        let ids = try (1...groups.count + 1).map { id throws(DeviceError) in try DeviceError.require(UInt8(exactly: id).flatMap(HIDReportID.init(rawValue:)), or: .unsupportedReport) }
        ledID = ids[groups.count]
        let inputs = zip(ids, groups)
        controls = Dictionary(
            uniqueKeysWithValues: inputs.lazy.flatMap { id, group in
                group.keys.enumerated().lazy.map { bit, usage in
                    let (byte, shift) = bit.quotientAndRemainder(dividingBy: UInt8.bitWidth)
                    return (HIDUsage(page: group.page, usage: usage), (id: id, byte: byte, mask: UInt8(1) << shift))
                }
            })
        neutral = inputs.map { id, group in HIDReport(type: .input, id: id, payload: Data(count: (group.keys.count + UInt8.bitWidth - 1) / UInt8.bitWidth)) }

        let (others, keyboard) = inputs.partitioned { $0.1.isKeyboard }
        let keys = keyboard.flatMap { id, group in Self.fields(group.keys, on: group.page, id: id, main: 0x81) }
        let output = Self.fields(Array(Self.leds), on: HIDUsage.LEDUsage.page, id: ledID, main: 0x91)
        let primary = Self.collection(page: HIDUsage.GenericDesktopUsage.page, usage: HIDUsage.GenericDesktopUsage.keyboard.rawValue, fields: keys + output)
        let secondary = others.flatMap { id, group in
            let usage: UInt16 =
                switch group.page {
                case HIDUsage.GenericDesktopUsage.page: HIDUsage.GenericDesktopUsage.systemControl.rawValue
                case HIDUsage.ConsumerUsage.page: HIDUsage.ConsumerUsage.consumerControl.rawValue
                default: 1
                }
            return Self.collection(page: group.page, usage: usage, fields: Self.fields(group.keys, on: group.page, id: id, main: 0x81))
        }
        descriptor = Data(chain(primary, secondary))
    }

    func change(_ change: KeyboardReport.Change) throws(DeviceError) -> Change {
        let (key, isDown) =
            switch change {
            case .pressed(let key): (key, true)
            case .released(let key): (key, false)
            }
        let control = try DeviceError.require(controls[key.canonical], or: .unsupportedReport)
        return Change(id: control.id, byte: control.byte, mask: control.mask, isDown: isDown)
    }

    // --- [DESCRIPTOR]

    private static func item(_ tag: UInt8, _ value: UInt16) -> [UInt8] {
        let low = UInt8(truncatingIfNeeded: value)
        return value <= UInt8.max ? [tag | 1, low] : [tag | 2, low, UInt8(value >> UInt8.bitWidth)]
    }

    private static func fields(_ keys: [UInt16], on page: UInt16, id: HIDReportID, main: UInt8) -> [UInt8] {
        let runs = keys.lazy.chunked { previous, next in previous &+ 1 == next }
        let usages: [UInt8] = runs.flatMap { run -> [UInt8] in
            let first = run[run.startIndex]
            return run.count == 1 ? item(0x08, first) : item(0x18, first) + item(0x28, run[run.endIndex - 1])
        }
        let padding = UInt8(-keys.count & (UInt8.bitWidth - 1))
        let items: [[UInt8]] = [[0x85, id.rawValue], item(0x04, page), [0x15, 0, 0x25, 1, 0x75, 1], item(0x94, UInt16(keys.count)), usages, [main, 2], padding == 0 ? [] : [0x95, padding, main, 3]]
        return items.flatMap(\.self)
    }

    private static func collection(page: UInt16, usage: UInt16, fields: [UInt8]) -> [UInt8] {
        let items: [[UInt8]] = [item(0x04, page), item(0x08, usage), [0xA1, 1], fields, [0xC0]]
        return items.flatMap(\.self)
    }
}
