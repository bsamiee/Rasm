package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct KeyboardLayoutFixture: Sendable {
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

    package static let ansiKeyboardType: UInt32 = 40

    private static let keyCount: Int = 128
    private static let modifierTableCount: Int = 16
    private static let noOutput: UInt16 = 0xFFFE
    private static let stateIndexMask: UInt16 = 0x4000
    private static let acuteState: UInt16 = 1
    private static let graveState: UInt16 = 2

    private static let digitsAndControls: [KeyMapping] = [
        KeyMapping(18, 0x0031, 0x0021), KeyMapping(19, 0x0032, 0x0040), KeyMapping(20, 0x0033, 0x0023), KeyMapping(21, 0x0034, 0x0024), KeyMapping(22, 0x0036, 0x005E), KeyMapping(23, 0x0035, 0x0025),
        KeyMapping(24, 0x003D, 0x002B), KeyMapping(25, 0x0039, 0x0028), KeyMapping(26, 0x0037, 0x0026), KeyMapping(27, 0x002D, 0x005F), KeyMapping(28, 0x0038, 0x002A), KeyMapping(29, 0x0030, 0x0029),
        KeyMapping(50, 0x0060, 0x007E)
    ]

    private static let topRowKeys: [KeyMapping] = [
        KeyMapping(12, 0x0071, 0x0051), KeyMapping(13, 0x0077, 0x0057), KeyMapping(14, 0x0065, 0x0045), KeyMapping(15, 0x0072, 0x0052), KeyMapping(17, 0x0074, 0x0054), KeyMapping(16, 0x0079, 0x0059),
        KeyMapping(32, 0x0075, 0x0055), KeyMapping(34, 0x0069, 0x0049), KeyMapping(31, 0x006F, 0x004F), KeyMapping(35, 0x0070, 0x0050), KeyMapping(33, 0x005B, 0x007B), KeyMapping(30, 0x005D, 0x007D),
        KeyMapping(42, 0x005C, 0x007C)
    ]

    private static let homeRowKeys: [KeyMapping] = [
        KeyMapping(0, 0x0061, 0x0041), KeyMapping(1, 0x0073, 0x0053), KeyMapping(2, 0x0064, 0x0044), KeyMapping(3, 0x0066, 0x0046), KeyMapping(5, 0x0067, 0x0047), KeyMapping(4, 0x0068, 0x0048),
        KeyMapping(38, 0x006A, 0x004A), KeyMapping(40, 0x006B, 0x004B), KeyMapping(37, 0x006C, 0x004C), KeyMapping(41, 0x003B, 0x003A), KeyMapping(39, 0x0027, 0x0022)
    ]

    private static let bottomAndControlKeys: [KeyMapping] = [
        KeyMapping(6, 0x007A, 0x005A), KeyMapping(7, 0x0078, 0x0058), KeyMapping(8, 0x0063, 0x0043), KeyMapping(9, 0x0076, 0x0056), KeyMapping(11, 0x0062, 0x0042), KeyMapping(45, 0x006E, 0x004E),
        KeyMapping(46, 0x006D, 0x004D), KeyMapping(43, 0x002C, 0x003C), KeyMapping(47, 0x002E, 0x003E), KeyMapping(44, 0x002F, 0x003F), KeyMapping(36, 0x000D, 0x000D), KeyMapping(48, 0x0009, 0x0009),
        KeyMapping(49, 0x0020, 0x0020), KeyMapping(51, 0x0008, 0x0008), KeyMapping(53, 0x001B, 0x001B)
    ]

    private static let usANSIMap: [KeyMapping] = digitsAndControls + topRowKeys + homeRowKeys + bottomAndControlKeys

    private static let deadKeyVowels: [DeadKeyVowel] = [
        DeadKeyVowel(0, 0x0061, 0x00E1, 0x00E0, 0x0041, 0x00C1, 0x00C0), DeadKeyVowel(14, 0x0065, 0x00E9, 0x00E8, 0x0045, 0x00C9, 0x00C8),
        DeadKeyVowel(34, 0x0069, 0x00ED, 0x00EC, 0x0049, 0x00CD, 0x00CC), DeadKeyVowel(31, 0x006F, 0x00F3, 0x00F2, 0x004F, 0x00D3, 0x00D2),
        DeadKeyVowel(32, 0x0075, 0x00FA, 0x00F9, 0x0055, 0x00DA, 0x00D9)
    ]

    // --- [LAYOUT]

    package static func usANSI(keyboardType: UInt32 = ansiKeyboardType) -> Data {
        let mappings = Dictionary(uniqueKeysWithValues: usANSIMap.map { mapping in (mapping.code, mapping) })
        let deadKeys: [Int: UInt16] = [14: stateIndexMask, 50: stateIndexMask | 1]
        let vowels: [Int: UInt16] = Dictionary(uniqueKeysWithValues: deadKeyVowels.enumerated().map { index, vowel in (vowel.code, stateIndexMask | UInt16(deadKeys.count + 2 * index)) })
        let keyTables: [[UInt8]] = [
            keyTable { code in vowels[code] ?? mappings[code]?.base }, keyTable { code in vowels[code].map { lower in lower + 1 } ?? mappings[code]?.shifted }, keyTable { code in deadKeys[code] },
            keyTable { _ in nil }
        ]
        let stateRecords: [[UInt8]] =
            [makeDeadKeyTriggerRecord(nextState: acuteState), makeDeadKeyTriggerRecord(nextState: graveState)]
            + deadKeyVowels.flatMap { vowel in
                [
                    makeVowelStateRecord(base: vowel.baseLower, acute: vowel.acuteLower, grave: vowel.graveLower),
                    makeVowelStateRecord(base: vowel.baseUpper, acute: vowel.acuteUpper, grave: vowel.graveUpper)
                ]
            }

        let keyboardTypes: [UInt32] = [0, keyboardType]
        let modifiersOffset = 12 + keyboardTypes.count * 28
        let modifierTables = (0..<modifierTableCount).map { (modifiers: Int) -> UInt8 in
            switch (modifiers & 2 != 0, modifiers & 8 != 0) {
            case (false, false): 0
            case (true, false): 1
            case (false, true): 2
            case (true, true): 3
            }
        }
        let modifiers = encode([0x3001, 0]) + UInt32(modifierTableCount).littleEndianBytes + modifierTables
        let charactersOffset = modifiersOffset + modifiers.count
        let characters = indexed(keyTables, after: encode([0x4001, UInt16(keyCount)]) + UInt32(keyTables.count).littleEndianBytes, at: charactersOffset)
        let statesOffset = charactersOffset + characters.count
        let states = indexed(stateRecords, after: encode([0x5001, UInt16(stateRecords.count)]), at: statesOffset)
        let terminatorsOffset = statesOffset + states.count
        let terminators = encode([0x6001, 2, 0x00B4, 0x0060])

        let header = encode([0x1002, 0x0100]) + [0, UInt32(keyboardTypes.count)].flatMap(\.littleEndianBytes)
        let sectionOffsets = [modifiersOffset, charactersOffset, statesOffset, terminatorsOffset, 0].flatMap { offset in UInt32(offset).littleEndianBytes }
        let typeHeaders = keyboardTypes.flatMap { (type: UInt32) -> [UInt8] in type.littleEndianBytes + type.littleEndianBytes + sectionOffsets }
        return Data([header, typeHeaders, modifiers, characters, states, terminators].joined())
    }

    // --- [ENCODING]

    private static func encode(_ fields: [UInt16]) -> [UInt8] { fields.flatMap(\.littleEndianBytes) }

    private static func keyTable(_ output: (_ code: Int) -> UInt16?) -> [UInt8] { encode((0..<keyCount).map { code in output(code) ?? noOutput }) }

    private static func indexed(_ sections: [[UInt8]], after header: [UInt8], at offset: Int) -> [UInt8] {
        let firstOffset = offset + header.count + sections.count * 4
        let offsets = sections.indices.map { index in UInt32(sections[..<index].reduce(firstOffset) { start, section in start + section.count }) }
        return header + offsets.flatMap(\.littleEndianBytes) + sections.joined()
    }

    private static func makeDeadKeyTriggerRecord(nextState: UInt16) -> [UInt8] { encode([noOutput, nextState, 0, 0x0001]) }

    private static func makeVowelStateRecord(base: UInt16, acute: UInt16, grave: UInt16) -> [UInt8] { encode([base, 0, 2, 0x0001, acuteState, acute, graveState, grave]) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger { package var littleEndianBytes: [UInt8] { (0..<(Self.bitWidth / UInt8.bitWidth)).map { index in UInt8(truncatingIfNeeded: self >> (index * UInt8.bitWidth)) } } }
