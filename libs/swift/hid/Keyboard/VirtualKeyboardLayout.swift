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
        let keys = keyboard.flatMap { id, group in Self.fields(group.keys, on: group.page, id: id, main: .input) }
        let output = Self.fields(Array(Self.leds), on: HIDUsage.LEDUsage.page, id: ledID, main: .output)
        let primary = HIDConnection.Descriptor.Tag.group(.genericDesktop(.keyboard), as: .application, keys + output)
        let secondary = others.flatMap { id, group in
            let usage: UInt16 =
                switch group.page {
                case HIDUsage.GenericDesktopUsage.page: HIDUsage.GenericDesktopUsage.systemControl.rawValue
                case HIDUsage.ConsumerUsage.page: HIDUsage.ConsumerUsage.consumerControl.rawValue
                default: 1
                }
            return HIDConnection.Descriptor.Tag.group(HIDUsage(page: group.page, usage: usage), as: .application, Self.fields(group.keys, on: group.page, id: id, main: .input))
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

    private static func fields(_ keys: [UInt16], on page: UInt16, id: HIDReportID, main: HIDConnection.Descriptor.Tag) -> [[UInt8]] {
        let runs = keys.chunked { previous, next in previous &+ 1 == next }
        let usages = runs.flatMap { run -> [[UInt8]] in
            let first = Int(run[run.startIndex])
            return run.count == 1
                ? [HIDConnection.Descriptor.Tag.usage.encoded(first)]
                : [HIDConnection.Descriptor.Tag.usageMinimum.encoded(first), HIDConnection.Descriptor.Tag.usageMaximum.encoded(Int(run[run.endIndex - 1]))]
        }
        let padding = -keys.count & (UInt8.bitWidth - 1)
        let flags = HIDConnection.Descriptor.Field.Flags.variable
        let size = HIDConnection.Descriptor.Tag.reportCount
        let fields = [
            HIDConnection.Descriptor.Tag.reportID.encoded(Int(id.rawValue)), HIDConnection.Descriptor.Tag.usagePage.encoded(Int(page)), HIDConnection.Descriptor.Tag.logicalMinimum.encoded(0),
            HIDConnection.Descriptor.Tag.logicalMaximum.encoded(1), HIDConnection.Descriptor.Tag.reportSize.encoded(1), size.encoded(keys.count)
        ]
        let fill = padding == 0 ? [] : [size.encoded(padding), main.encoded(Int(flags.union(.constant).rawValue))]
        return fields + usages + [main.encoded(Int(flags.rawValue))] + fill
    }
}
