public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct KeyboardLayoutFixture: Sendable {
    // --- [TYPES]

    private struct KeyMapping: Sendable {
        let code: Int
        let base: UInt16
        let shifted: UInt16

        init(_ code: Int, _ base: UInt16, _ shifted: UInt16) {
            self.code = code
            self.base = base
            self.shifted = shifted
        }
    }

    private struct DeadKeyVowel: Sendable {
        let code: Int
        let baseLower: UInt16
        let acuteLower: UInt16
        let graveLower: UInt16
        let baseUpper: UInt16
        let acuteUpper: UInt16
        let graveUpper: UInt16

        init(_ code: Int, _ baseLower: UInt16, _ acuteLower: UInt16, _ graveLower: UInt16, _ baseUpper: UInt16, _ acuteUpper: UInt16, _ graveUpper: UInt16) {
            self.code = code
            self.baseLower = baseLower
            self.acuteLower = acuteLower
            self.graveLower = graveLower
            self.baseUpper = baseUpper
            self.acuteUpper = acuteUpper
            self.graveUpper = graveUpper
        }
    }

    // --- [CONSTANTS]

    public static let ansiKeyboardType: UInt32 = 40

    private static let keyCount: Int = 128
    private static let modifierTableCount: Int = 16
    private static let noOutput: UInt16 = 0xFFFE
    private static let stateIndexMask: UInt16 = 0x4000
    private static let acuteState: UInt16 = 1
    private static let graveState: UInt16 = 2

    private static let digitsAndControls: [KeyMapping] = [
        KeyMapping(18, 0x0031, 0x0021),
        KeyMapping(19, 0x0032, 0x0040),
        KeyMapping(20, 0x0033, 0x0023),
        KeyMapping(21, 0x0034, 0x0024),
        KeyMapping(22, 0x0036, 0x005E),
        KeyMapping(23, 0x0035, 0x0025),
        KeyMapping(24, 0x003D, 0x002B),
        KeyMapping(25, 0x0039, 0x0028),
        KeyMapping(26, 0x0037, 0x0026),
        KeyMapping(27, 0x002D, 0x005F),
        KeyMapping(28, 0x0038, 0x002A),
        KeyMapping(29, 0x0030, 0x0029),
        KeyMapping(50, 0x0060, 0x007E),
    ]

    private static let topRowKeys: [KeyMapping] = [
        KeyMapping(12, 0x0071, 0x0051),
        KeyMapping(13, 0x0077, 0x0057),
        KeyMapping(14, 0x0065, 0x0045),
        KeyMapping(15, 0x0072, 0x0052),
        KeyMapping(17, 0x0074, 0x0054),
        KeyMapping(16, 0x0079, 0x0059),
        KeyMapping(32, 0x0075, 0x0055),
        KeyMapping(34, 0x0069, 0x0049),
        KeyMapping(31, 0x006F, 0x004F),
        KeyMapping(35, 0x0070, 0x0050),
        KeyMapping(33, 0x005B, 0x007B),
        KeyMapping(30, 0x005D, 0x007D),
        KeyMapping(42, 0x005C, 0x007C),
    ]

    private static let homeRowKeys: [KeyMapping] = [
        KeyMapping(0, 0x0061, 0x0041),
        KeyMapping(1, 0x0073, 0x0053),
        KeyMapping(2, 0x0064, 0x0044),
        KeyMapping(3, 0x0066, 0x0046),
        KeyMapping(5, 0x0067, 0x0047),
        KeyMapping(4, 0x0068, 0x0048),
        KeyMapping(38, 0x006A, 0x004A),
        KeyMapping(40, 0x006B, 0x004B),
        KeyMapping(37, 0x006C, 0x004C),
        KeyMapping(41, 0x003B, 0x003A),
        KeyMapping(39, 0x0027, 0x0022),
    ]

    private static let bottomAndControlKeys: [KeyMapping] = [
        KeyMapping(6, 0x007A, 0x005A),
        KeyMapping(7, 0x0078, 0x0058),
        KeyMapping(8, 0x0063, 0x0043),
        KeyMapping(9, 0x0076, 0x0056),
        KeyMapping(11, 0x0062, 0x0042),
        KeyMapping(45, 0x006E, 0x004E),
        KeyMapping(46, 0x006D, 0x004D),
        KeyMapping(43, 0x002C, 0x003C),
        KeyMapping(47, 0x002E, 0x003E),
        KeyMapping(44, 0x002F, 0x003F),
        KeyMapping(36, 0x000D, 0x000D),
        KeyMapping(48, 0x0009, 0x0009),
        KeyMapping(49, 0x0020, 0x0020),
        KeyMapping(51, 0x0008, 0x0008),
        KeyMapping(53, 0x001B, 0x001B),
    ]

    private static let usANSIMap: [KeyMapping] = digitsAndControls + topRowKeys + homeRowKeys + bottomAndControlKeys

    private static let deadKeyVowels: [DeadKeyVowel] = [
        DeadKeyVowel(0, 0x0061, 0x00E1, 0x00E0, 0x0041, 0x00C1, 0x00C0),
        DeadKeyVowel(14, 0x0065, 0x00E9, 0x00E8, 0x0045, 0x00C9, 0x00C8),
        DeadKeyVowel(34, 0x0069, 0x00ED, 0x00EC, 0x0049, 0x00CD, 0x00CC),
        DeadKeyVowel(31, 0x006F, 0x00F3, 0x00F2, 0x004F, 0x00D3, 0x00D2),
        DeadKeyVowel(32, 0x0075, 0x00FA, 0x00F9, 0x0055, 0x00DA, 0x00D9),
    ]

    // --- [LAYOUT]

    public static func usANSI(keyboardType: UInt32 = ansiKeyboardType) -> Data {
        var bytes: [UInt8] = []
        let headerCount = 2
        let headerSize = 12 + headerCount * 28
        bytes.append(contentsOf: repeatElement(UInt8(0), count: headerSize))

        let modifiersOffset = UInt32(bytes.count)
        appendUInt16(0x3001, to: &bytes)
        appendUInt16(0, to: &bytes)
        appendUInt32(UInt32(modifierTableCount), to: &bytes)
        for index in 0..<modifierTableCount {
            let shifted: Bool = (index & 2) != 0
            let optioned: Bool = (index & 8) != 0
            let table: UInt8 =
                switch (shifted, optioned) {
                    case (false, false): 0
                    case (true, false): 1
                    case (false, true): 2
                    case (true, true): 3
                }
            bytes.append(table)
        }
        padToFour(&bytes)

        let charIndexOffset = UInt32(bytes.count)
        let tableCount = 4
        appendUInt16(0x4001, to: &bytes)
        appendUInt16(UInt16(keyCount), to: &bytes)
        appendUInt32(UInt32(tableCount), to: &bytes)
        let offsetsStart: Int = bytes.count
        bytes.append(contentsOf: repeatElement(UInt8(0), count: tableCount * 4))

        var tableBase = [UInt16](repeating: noOutput, count: keyCount)
        var tableShift = [UInt16](repeating: noOutput, count: keyCount)
        var tableOption = [UInt16](repeating: noOutput, count: keyCount)
        let tableShiftOption = [UInt16](repeating: noOutput, count: keyCount)

        for mapping in usANSIMap {
            tableBase[mapping.code] = mapping.base
            tableShift[mapping.code] = mapping.shifted
        }

        var stateRecords: [Data] = [
            makeDeadKeyTriggerRecord(nextState: acuteState),
            makeDeadKeyTriggerRecord(nextState: graveState),
        ]
        tableOption[14] = stateIndexMask | 0
        tableOption[50] = stateIndexMask | 1

        for vowel in deadKeyVowels {
            let lowerRecordIndex = UInt16(stateRecords.count)
            stateRecords.append(makeVowelStateRecord(base: vowel.baseLower, acute: vowel.acuteLower, grave: vowel.graveLower))
            tableBase[vowel.code] = stateIndexMask | lowerRecordIndex

            let upperRecordIndex = UInt16(stateRecords.count)
            stateRecords.append(makeVowelStateRecord(base: vowel.baseUpper, acute: vowel.acuteUpper, grave: vowel.graveUpper))
            tableShift[vowel.code] = stateIndexMask | upperRecordIndex
        }

        let tables: [[UInt16]] = [tableBase, tableShift, tableOption, tableShiftOption]
        for (tableIndex, table) in tables.enumerated() {
            let tableOffset = UInt32(bytes.count)
            writeUInt32(tableOffset, at: offsetsStart + tableIndex * 4, in: &bytes)
            for entry in table {
                appendUInt16(entry, to: &bytes)
            }
        }
        padToFour(&bytes)

        let stateIndexOffset = UInt32(bytes.count)
        appendUInt16(0x5001, to: &bytes)
        appendUInt16(UInt16(stateRecords.count), to: &bytes)
        let stateOffsetsStart: Int = bytes.count
        bytes.append(contentsOf: repeatElement(UInt8(0), count: stateRecords.count * 4))
        for (recordIndex, record) in stateRecords.enumerated() {
            let recordOffset = UInt32(bytes.count)
            writeUInt32(recordOffset, at: stateOffsetsStart + recordIndex * 4, in: &bytes)
            bytes.append(contentsOf: record)
        }
        padToFour(&bytes)

        let terminatorsOffset = UInt32(bytes.count)
        appendUInt16(0x6001, to: &bytes)
        appendUInt16(2, to: &bytes)
        appendUInt16(0x00B4, to: &bytes)
        appendUInt16(0x0060, to: &bytes)
        padToFour(&bytes)

        writeUInt16(0x1002, at: 0, in: &bytes)
        writeUInt16(0x0100, at: 2, in: &bytes)
        writeUInt32(0, at: 4, in: &bytes)
        writeUInt32(UInt32(headerCount), at: 8, in: &bytes)

        let typeRanges: [(first: UInt32, last: UInt32)] = [(0, 0), (keyboardType, keyboardType)]
        for (index, range) in typeRanges.enumerated() {
            let base: Int = 12 + index * 28
            writeUInt32(range.first, at: base, in: &bytes)
            writeUInt32(range.last, at: base + 4, in: &bytes)
            writeUInt32(modifiersOffset, at: base + 8, in: &bytes)
            writeUInt32(charIndexOffset, at: base + 12, in: &bytes)
            writeUInt32(stateIndexOffset, at: base + 16, in: &bytes)
            writeUInt32(terminatorsOffset, at: base + 20, in: &bytes)
            writeUInt32(0, at: base + 24, in: &bytes)
        }

        return Data(bytes)
    }

    // --- [ENCODING]

    private static func makeDeadKeyTriggerRecord(nextState: UInt16) -> Data {
        var bytes: [UInt8] = []
        appendUInt16(noOutput, to: &bytes)
        appendUInt16(nextState, to: &bytes)
        appendUInt16(0, to: &bytes)
        appendUInt16(0x0001, to: &bytes)
        return Data(bytes)
    }

    private static func makeVowelStateRecord(base: UInt16, acute: UInt16, grave: UInt16) -> Data {
        var bytes: [UInt8] = []
        appendUInt16(base, to: &bytes)
        appendUInt16(0, to: &bytes)
        appendUInt16(2, to: &bytes)
        appendUInt16(0x0001, to: &bytes)
        appendUInt16(acuteState, to: &bytes)
        appendUInt16(acute, to: &bytes)
        appendUInt16(graveState, to: &bytes)
        appendUInt16(grave, to: &bytes)
        return Data(bytes)
    }

    private static func appendUInt16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private static func appendUInt32(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private static func writeUInt16(_ value: UInt16, at offset: Int, in bytes: inout [UInt8]) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private static func writeUInt32(_ value: UInt32, at offset: Int, in bytes: inout [UInt8]) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private static func padToFour(_ bytes: inout [UInt8]) {
        let remainder: Int = bytes.count % 4
        if remainder != 0 {
            bytes.append(contentsOf: repeatElement(UInt8(0), count: 4 - remainder))
        }
    }
}
