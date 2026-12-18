internal import Carbon.HIToolbox
internal import CoreServices.CarbonCore
package import Foundation

package struct KeyboardLayoutFixture: Sendable {
    private enum Table: UInt8, CaseIterable, Sendable {
        case base
        case shifted
        case option
        case shiftOption
        case fallback
    }

    private enum State: UInt16, CaseIterable, Sendable {
        case acute = 1
        case grave
        case stacked

        var terminator: UInt16 {
            switch self {
            case .acute: 0x00B4
            case .grave: 0x0060
            case .stacked: 0x02CB
            }
        }
    }

    private enum TextSequence: UInt16, CaseIterable, Sendable {
        case letters
        case technologist
        case stackedA

        var text: String {
            switch self {
            case .letters: "ab"
            case .technologist: "👩‍💻"
            case .stackedA: "a\u{0300}\u{0301}"
            }
        }

        var reference: UInt16 { UInt16(kUCKeyOutputSequenceIndexMask) | rawValue }
    }

    package static let ansiKeyboardType: UInt32 = 40
    private static let mappedKeyboardTypes: ClosedRange<UInt32> = 31...255
    private static let noOutput: UInt16 = 0xFFFE

    private static let rows: [(keys: [Int], base: String, shifted: String)] = [
        (
            [kVK_ANSI_Grave, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0, kVK_ANSI_Minus, kVK_ANSI_Equal], "`1234567890-=",
            "~!@#$%^&*()_+"
        ),
        (
            [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_E, kVK_ANSI_R, kVK_ANSI_T, kVK_ANSI_Y, kVK_ANSI_U, kVK_ANSI_I, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket, kVK_ANSI_Backslash],
            "qwertyuiop[]\\", "QWERTYUIOP{}|"
        ), ([kVK_ANSI_A, kVK_ANSI_S, kVK_ANSI_D, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_Semicolon, kVK_ANSI_Quote], "asdfghjkl;'", "ASDFGHJKL:\""),
        ([kVK_ANSI_Z, kVK_ANSI_X, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_B, kVK_ANSI_N, kVK_ANSI_M, kVK_ANSI_Comma, kVK_ANSI_Period, kVK_ANSI_Slash], "zxcvbnm,./", "ZXCVBNM<>?"),
        ([kVK_Return, kVK_Tab, kVK_Space, kVK_Delete, kVK_Escape], "\r\t \u{08}\u{1B}", "\r\t \u{08}\u{1B}")
    ]

    package let data: Data
    private let damage: [(field: String, edit: (offset: Int, replacement: [UInt8]))]

    package var corruptions: [(field: String, data: Data)] {
        damage.map { field, edit in (field, data.prefix(edit.offset) + Data(edit.replacement) + data.dropFirst(edit.offset + edit.replacement.count)) }
    }

    package static let usANSI: Self = {
        let ordinary = Dictionary(
            uniqueKeysWithValues: rows.flatMap { keys, base, shifted in
                let unshifted = Array(base.utf16)
                let uppercase = Array(shifted.utf16)
                return keys.enumerated().map { index, key in (key, (base: unshifted[index], shifted: uppercase[index])) }
            })
        let vowels: [(key: Int, acute: String, grave: String)] = [(kVK_ANSI_A, "áÁ", "àÀ"), (kVK_ANSI_E, "éÉ", "èÈ"), (kVK_ANSI_I, "íÍ", "ìÌ"), (kVK_ANSI_O, "óÓ", "òÒ"), (kVK_ANSI_U, "úÚ", "ùÙ")]
        let triggers: [(table: Table, key: Int, bytes: [UInt8])] = [
            (.option, kVK_ANSI_E, terminalRecord(output: noOutput, next: .acute, entries: [])),
            (.option, kVK_ANSI_Grave, words([noOutput, State.grave.rawValue, 1, UInt16(kUCKeyStateEntryRangeFormat), State.acute.rawValue]) + [0, 1] + words([noOutput, State.stacked.rawValue]))
        ]
        let records =
            triggers
            + vowels.flatMap { key, acute, grave in
                let glyphs =
                    switch ordinary[key] {
                    case let glyphs?: glyphs
                    case nil: preconditionFailure("Missing ANSI mapping for virtual key \(key)")
                    }
                return [Table.base, .shifted].enumerated().map { index, table in
                    let output = table == .base ? glyphs.base : glyphs.shifted
                    let pair: [(State, UInt16)] = [(.acute, Array(acute.utf16)[index]), (.grave, Array(grave.utf16)[index])]
                    let entries = key == kVK_ANSI_A && table == .base ? pair + [(.stacked, TextSequence.stackedA.reference)] : pair
                    return (table, key, terminalRecord(output: output, entries: entries))
                }
            }
        let keyCount = 128
        let tables = Table.allCases.map { table in
            let references = Dictionary(
                uniqueKeysWithValues: records.enumerated().compactMap { index, record in record.table == table ? (record.key, UInt16(kUCKeyOutputStateIndexMask) | UInt16(index)) : nil })
            return words(
                (0..<keyCount).map { key in
                    let output: UInt16 =
                        switch (table, key) {
                        case (.base, _): ordinary[key]?.base ?? noOutput
                        case (.shifted, _): ordinary[key]?.shifted ?? noOutput
                        case (.option, kVK_ANSI_Q): TextSequence.letters.reference
                        case (.option, kVK_ANSI_X): TextSequence.technologist.reference
                        case (.fallback, kVK_ANSI_A): UInt16(0x03B1)
                        default: noOutput
                        }
                    return references[key] ?? output
                })
        }

        let shift = shiftKey >> 8
        let option = optionKey >> 8
        let tableNumbers = (0..<(2 * option)).map { modifiers in
            switch (modifiers & shift != 0, modifiers & option != 0) {
            case (false, false): Table.base
            case (true, false): .shifted
            case (false, true): .option
            case (true, true): .shiftOption
            }
        }
        let firstHeader = position(\UCKeyboardLayout.keyboardTypeList)
        let ansiHeader = firstHeader + MemoryLayout<UCKeyboardTypeHeader>.stride
        let fallbackOffset = ansiHeader + MemoryLayout<UCKeyboardTypeHeader>.stride
        let fallback = modifiers([.fallback], default: .fallback)
        let modifierOffset = fallbackOffset + fallback.count
        let ansiModifiers = modifiers(tableNumbers, default: .base)
        let characterOffset = modifierOffset + ansiModifiers.count
        let characters = absoluteIndex(tables, prefix: words([UInt16(kUCKeyToCharTableIndexFormat), UInt16(keyCount)]) + words([UInt32(tables.count)]), at: characterOffset)
        let stateOffset = characterOffset + characters.bytes.count
        let states = absoluteIndex(records.map(\.bytes), prefix: words([UInt16(kUCKeyStateRecordsIndexFormat), UInt16(records.count)]), at: stateOffset)
        let terminatorOffset = stateOffset + states.bytes.count
        let terminators = padded(words([UInt16(kUCKeyStateTerminatorsFormat), UInt16(State.allCases.count)] + State.allCases.map(\.terminator)))
        let sequenceOffset = terminatorOffset + terminators.count
        let sequences = TextSequence.allCases.map { words(Array($0.text.utf16)) }
        let sequencePrefix = words([UInt16(kUCKeySequenceDataIndexFormat), UInt16(sequences.count)])
        let sequenceBounds = boundaries(sequences, startingAt: sequencePrefix.count + (sequences.count + 1) * MemoryLayout<UInt16>.size)
        let sequenceIndex = padded(sequencePrefix + words(sequenceBounds.map(UInt16.init)) + sequences.joined())
        let featureOffset = sequenceOffset + sequenceIndex.count
        let longestSequence = TextSequence.allCases.map { $0.text.utf16.count }.max() ?? 0
        let features = words([UInt16(kUCKeyLayoutFeatureInfoFormat), 0]) + words([UInt32(longestSequence + 1)])
        let commonOffsets = [characterOffset, stateOffset, terminatorOffset, sequenceOffset].map(UInt32.init)
        let typeHeaders = words([0, 0, UInt32(fallbackOffset)] + commonOffsets) + words([mappedKeyboardTypes.lowerBound, mappedKeyboardTypes.upperBound, UInt32(modifierOffset)] + commonOffsets)
        let header = words([UInt16(kUCKeyLayoutHeaderFormat), 0x0100]) + words([UInt32(featureOffset), UInt32(typeHeaders.count / MemoryLayout<UCKeyboardTypeHeader>.stride)])
        let data = Data([header, typeHeaders, fallback, ansiModifiers, characters.bytes, states.bytes, terminators, sequenceIndex, features].joined())

        func outside(_ field: KeyPath<UCKeyboardTypeHeader, UInt32>) -> (Int, [UInt8]) { (position(field, at: ansiHeader), words([UInt32(data.count)])) }
        let damage: [(field: String, edit: (offset: Int, replacement: [UInt8]))] = [
            ("header format", (position(\UCKeyboardLayout.keyLayoutHeaderFormat), words([UInt16.max]))),
            ("missing keyboard headers", (position(\UCKeyboardLayout.keyboardTypeCount), words([UInt32.zero]))),
            ("oversized keyboard header count", (position(\UCKeyboardLayout.keyboardTypeCount), words([UInt32.max]))),
            ("feature table address", (position(\UCKeyboardLayout.keyLayoutFeatureInfoOffset), words([UInt32(data.count)]))),
            ("modifier table address", outside(\UCKeyboardTypeHeader.keyModifiersToTableNumOffset)),
            ("default modifier selects missing table", (position(\UCKeyModifiersToTableNum.defaultTableNum, at: modifierOffset), words([UInt16(tables.count)]))),
            ("explicit modifier selects missing table", (position(\UCKeyModifiersToTableNum.tableNum, at: modifierOffset), [UInt8(tables.count)])),
            ("empty key table", (position(\UCKeyToCharTableIndex.keyToCharTableSize, at: characterOffset), words([UInt16.zero]))),
            ("key references missing state record", (characters.starts[0], words([UInt16(kUCKeyOutputStateIndexMask) | UInt16(records.count)]))),
            ("state table address", outside(\UCKeyboardTypeHeader.keyStateRecordsIndexOffset)),
            ("state record entry count", (position(\UCKeyStateRecord.stateEntryCount, at: states.starts[0]), words([UInt16.max]))),
            ("terminator table address", outside(\UCKeyboardTypeHeader.keyStateTerminatorsOffset)), ("sequence table address", outside(\UCKeyboardTypeHeader.keySequenceDataIndexOffset)),
            ("misaligned sequence boundary", (position(\UCKeySequenceDataIndex.charSequenceOffsets, at: sequenceOffset), words([UInt16(sequenceBounds[0] + 1)]))),
            ("descending sequence boundaries", (position(\UCKeySequenceDataIndex.charSequenceOffsets, at: sequenceOffset), words([UInt16(sequenceBounds[1]), UInt16(sequenceBounds[0])])))
        ]
        return Self(data: data, damage: damage)
    }()

    private static func position<Header, Field>(_ field: KeyPath<Header, Field>, at address: Int = 0) -> Int {
        switch MemoryLayout<Header>.offset(of: field) {
        case let offset?: address + offset
        case nil: preconditionFailure("Missing SDK field offset for \(field)")
        }
    }

    private static func words<Word: FixedWidthInteger>(_ values: [Word]) -> [UInt8] {
        values.flatMap { value in (0..<MemoryLayout<Word>.size).map { byte in UInt8(truncatingIfNeeded: value >> (byte * UInt8.bitWidth)) } }
    }

    private static func padded(_ bytes: [UInt8]) -> [UInt8] {
        let alignment = MemoryLayout<UInt32>.size
        return bytes + Array(repeating: 0, count: (alignment - bytes.count % alignment) % alignment)
    }

    private static func modifiers(_ tables: [Table], default fallback: Table) -> [UInt8] {
        padded(words([UInt16(kUCKeyModifiersToTableNumFormat), UInt16(fallback.rawValue)]) + words([UInt32(tables.count)]) + tables.map(\.rawValue))
    }

    private static func boundaries(_ sections: [[UInt8]], startingAt start: Int) -> [Int] {
        sequence(first: (index: 0, offset: start)) { boundary in sections.indices.contains(boundary.index) ? (boundary.index + 1, boundary.offset + sections[boundary.index].count) : nil }.map(
            \.offset)
    }

    private static func absoluteIndex(_ sections: [[UInt8]], prefix: [UInt8], at address: Int) -> (bytes: [UInt8], starts: [Int]) {
        let starts = Array(boundaries(sections, startingAt: address + prefix.count + sections.count * MemoryLayout<UInt32>.size).dropLast())
        return (padded(prefix + words(starts.map(UInt32.init)) + sections.joined()), starts)
    }

    private static func terminalRecord(output: UInt16, next: State? = nil, entries: [(State, UInt16)]) -> [UInt8] {
        words([output, next?.rawValue ?? 0, UInt16(entries.count), UInt16(kUCKeyStateEntryTerminalFormat)] + entries.flatMap { state, character in [state.rawValue, character] })
    }
}
