internal import Algorithms
internal import Carbon.HIToolbox
internal import CoreGraphics
internal import CoreServices.CarbonCore
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Keyboard

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [RESOURCES]

private let (silent, stateOutput, sequenceOutput) = (UInt16(0xFFFE), UInt16(kUCKeyOutputStateIndexMask), UInt16(kUCKeyOutputSequenceIndexMask))

private struct LayoutResource {
    private(set) var bytes: Data

    init(types: Int) { bytes = Data(count: MemoryLayout<UCKeyboardLayout>.size + (types - 1) * MemoryLayout<UCKeyboardTypeHeader>.stride) }

    mutating func place(_ parts: Data...) -> UInt32 {
        bytes.append(Data(count: -bytes.count & 3))
        defer { bytes.append(contentsOf: parts.joined()) }
        return UInt32(bytes.count)
    }

    func headed(by header: Data) -> Data { header + bytes.dropFirst(header.count) }
}

private struct DeadState: Sendable {
    let output: UInt16
    let next: UInt16
    let entries: [(state: UInt16, output: UInt16, next: UInt16)]
}

func layout(_ keys: [Int: UnicodeScalar]) -> KeyboardLayout { unsafe KeyboardLayout(data: layoutData([keys.mapValues { letter in UInt16(letter.value) }]), keyboardType: 40) }

private func layoutData(
    _ tables: [[Int: UInt16]], variants: [(types: RangeSet<UInt32>, tables: [[Int: UInt16]])] = [], states: [DeadState] = [], terminators: [UInt16] = [], sequences: [String] = []
) -> Data {
    let layouts = [(types: RangeSet<UInt32>(0..<1), tables: tables)] + variants
    let headerCount = layouts.reduce(0) { count, layout in count + layout.types.ranges.count }
    var resource = LayoutResource(types: headerCount)
    let layers = columns.enumerated().map { index, column in (column.carbon, UInt8(index)) }
    let tablesByMask = Dictionary(uniqueKeysWithValues: layers + [(cmdKey | shiftKey, UInt8(columns.count - 1))])
    let modifiers = Data((0..<32).map { mask in tablesByMask[mask << 8] ?? 0 })
    let modifierOffset = resource.place(words([UInt16(kUCKeyModifiersToTableNumFormat), 0]), words([UInt32(modifiers.count)]), modifiers)
    let records = states.map { state in
        resource.place(
            words([state.output, state.next, UInt16(state.entries.count), UInt16(kUCKeyStateEntryRangeFormat)]), words(state.entries.flatMap { entry in [entry.state, 0, entry.output, entry.next] }))
    }
    let header = [UInt16(kUCKeySequenceDataIndexFormat), UInt16(sequences.count)]
    let start = (header.count + sequences.count + 1) * MemoryLayout<UInt16>.stride
    let offsets = sequences.reductions(start) { offset, sequence in offset + sequence.utf16.count * MemoryLayout<UniChar>.stride }
    let shared = [
        resource.place(words([UInt16(kUCKeyStateRecordsIndexFormat), UInt16(records.count)]), words(records)),
        resource.place(words([UInt16(kUCKeyStateTerminatorsFormat), UInt16(terminators.count)] + terminators)),
        resource.place(words(header + offsets.map { UInt16($0) }), words(sequences.flatMap(\.utf16)))
    ]
    let entries = layouts.flatMap { types, tables -> [UInt32] in
        let layers = (tables + Array(repeating: [:], count: max(0, columns.count - 1 - tables.count)) + [tables[0]]).prefix(columns.count)
        let offsets = layers.map { table in resource.place(words((0..<128).map { code in table[code] ?? silent })) }
        let index = resource.place(words([UInt16(kUCKeyToCharTableIndexFormat), 128]), words([UInt32(offsets.count)] + offsets))
        return types.ranges.flatMap { range in [range.lowerBound, range.upperBound - 1, modifierOffset, index] + shared }
    }
    return resource.headed(by: words([UInt16(kUCKeyLayoutHeaderFormat), 0x0100]) + words([0, UInt32(headerCount)] + entries))
}

private func words<Word: FixedWidthInteger & BitwiseCopyable>(_ values: [Word]) -> Data { values.withUnsafeBytes { bytes in unsafe Data(bytes) } }

// --- [LAYOUTS]

private let accented: Data = {
    let plain: [Int: UInt16] = [kVK_ANSI_A: 97, kVK_ANSI_E: stateOutput | 1, kVK_ANSI_K: 107, kVK_ANSI_X: 120, kVK_ANSI_M: sequenceOutput | 0, kVK_ANSI_N: sequenceOutput | 1]
    let option: [Int: UInt16] = [kVK_ANSI_E: stateOutput | 0, kVK_ANSI_I: stateOutput | 2]
    let others: [[Int: UInt16]] = [[kVK_ANSI_A: 65, kVK_ANSI_E: 69], option, [kVK_ANSI_A: 0x00C5], [kVK_ANSI_A: 1]]
    let greek = [plain.merging([kVK_ANSI_A: 0x03B1]) { _, letter in letter }] + others
    let states = [
        DeadState(output: silent, next: 1, entries: [(1, silent, 1)]), DeadState(output: 101, next: 0, entries: [(1, 0x00E9, 0), (2, 0x00EA, 0), (3, 0x1EBF, 0)]),
        DeadState(output: silent, next: 2, entries: [(1, silent, 3), (2, silent, 2)])
    ]
    let layouts = [PhysicalKeyboardLayoutType(kKeyboardISO), PhysicalKeyboardLayoutType(kKeyboardJIS)]
    let alternate = (1..<(UInt32(UInt8.max) + 1)).indices { type in layouts.contains(KBGetLayoutType(Int16(type))) }
    return layoutData([plain] + others, variants: [(alternate, greek)], states: states, terminators: [0x00B4, 0x02C6, sequenceOutput | 2], sequences: ["😀", "x\u{0301}", "´ˆ"])
}()

private let columns: [(modifiers: Set<Modifier>, carbon: Int)] = [
    ([], 0), ([.shift], shiftKey), ([.option], optionKey), ([.shift, .option], shiftKey | optionKey), ([.control], controlKey), ([.command], cmdKey)
]

private func accentedLayout(keyboardType: UInt32 = 40, editing edit: (inout Data) -> Void = { _ in }) -> KeyboardLayout {
    var data = accented
    edit(&data)
    return unsafe KeyboardLayout(data: data, keyboardType: keyboardType)
}

private func systemTranslation(of key: CGKeyCode, carbon: Int, keyboardType: UInt32) throws -> (text: String, isPending: Bool) {
    try withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { units in
        var (state, length) = (UInt32(0), 0)
        let status = unsafe accented.withUnsafeBytes { bytes in
            unsafe UCKeyTranslate(
                bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self), key, UInt16(kUCKeyActionDown), UInt32(carbon >> 8), keyboardType, 0, &state, units.count, &length, units.baseAddress)
        }
        try #require(status == noErr)
        return unsafe (String(decoding: units.prefix(length), as: UTF16.self), UInt16(truncatingIfNeeded: state) != 0)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct KeyboardLayoutTests {

    // --- [TRANSLATION]

    @Test(arguments: [(40, "a"), (41, "α"), (42, "α")] as [(UInt32, String)]) func everyKeyTranslatesAsTheSystemDoesOnItsKeyboardType(keyboardType: UInt32, letter: String) throws {
        let layout = accentedLayout(keyboardType: keyboardType)
        expectNoDifference(layout.translate(CGKeyCode(kVK_ANSI_A))?.text, letter)
        let wrong = try columns.flatMap { modifiers, carbon -> [String] in
            try (CGKeyCode(0)..<128).filter { key in
                let (text, isPending) = try systemTranslation(of: key, carbon: carbon, keyboardType: keyboardType)
                let typed = layout.translate(key, flags: CGEventFlags(modifiers))
                return typed?.text ?? "" != text || (typed?.deadKey != nil) != isPending
            }.map { key in "\(modifiers) \(key)" }
        }
        expectNoDifference(wrong, [])
    }

    @Test func aPendingAccentComposesOnlyOnItsOwnLayout() throws {
        let layout = accentedLayout()
        let (e, x, i) = (CGKeyCode(kVK_ANSI_E), CGKeyCode(kVK_ANSI_X), CGKeyCode(kVK_ANSI_I))
        let acute = try #require(layout.translate(e, flags: .maskAlternate))
        expectNoDifference(acute.text, "")
        expectNoDifference([layout.translate(e, after: acute.deadKey)?.text, layout.translate(x, after: acute.deadKey)?.text], ["é", "´x"])
        let stacked = try #require(layout.translate(i, flags: .maskAlternate, after: acute.deadKey))
        expectNoDifference(layout.translate(e, after: stacked.deadKey)?.text, "ế")
        let strangers = [accentedLayout(keyboardType: 41), accentedLayout { data in data.append(0) }]
        expectNoDifference(strangers.map { stranger in stranger.translate(e, after: acute.deadKey)?.text }, ["e", "e"])
    }

    @Test(arguments: [("é", [kVK_ANSI_E, kVK_ANSI_E]), ("ế", [kVK_ANSI_E, kVK_ANSI_I, kVK_ANSI_E]), ("😀", [kVK_ANSI_M]), ("x\u{0301}", [kVK_ANSI_N]), ("ж", nil)] as [(Character, [Int]?)])
    func aCharacterTakesItsShortestPathThroughTheAccents(character: Character, codes: [Int]?) {
        let strokes = accentedLayout().strokes(typing: character)
        expectNoDifference(strokes?.map { stroke in Int(stroke.code) }, codes)
        expectNoDifference(strokes?.dropLast().map(\.text), codes?.dropLast().map { _ in .deadKey })
    }

    // --- [SHORTCUTS]

    @Test(arguments: [([.command], "c"), ([.command, .shift], "C")] as [(Set<Modifier>, String)]) func commandMovesALetterToItsOwnKey(modifiers: Set<Modifier>, text: String) throws {
        let plain = [kVK_ANSI_I: UInt16(99), kVK_ANSI_C: 106]
        let data = layoutData([plain, [kVK_ANSI_I: 67, kVK_ANSI_C: 74], [:], [:], [:], [kVK_ANSI_C: 99, kVK_ANSI_I: 105]])
        let layout = unsafe KeyboardLayout(data: data, keyboardType: 40)
        expectNoDifference(try KeyChord(.character("c"), modifiers).shortcut(on: [layout]), SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_C), modifiers: modifiers))
        expectNoDifference(layout.translate(CGKeyCode(kVK_ANSI_C), flags: CGEventFlags(modifiers))?.text, text)
        expectNoDifference(layout.strokes(typing: "c")?.map(\.code), [CGKeyCode(kVK_ANSI_I)])
    }

    @Test func aShortcutPrefersTheFirstDirectKeyOverAComposedOne() throws {
        let layouts = [accentedLayout(), layout([kVK_ANSI_Q: "k"]), layout([kVK_ANSI_W: "é"])]
        let codes = try ["k", "é"].map { (letter: Character) throws(KeyboardError) in try KeyChord(.character(letter), [.command]).shortcut(on: layouts).keyCode }
        expectNoDifference(codes, [CGKeyCode(kVK_ANSI_K), CGKeyCode(kVK_ANSI_W)])
    }

    // --- [IDENTITY]

    @Test func equalMapsMatchUnderDifferentSelectionsWithoutBeingEqual() {
        let sources = ["a", "b"].map { id in KeyboardLayout.InputSource(id: id, modeID: nil, localizedName: id, languages: ["en"]) }
        let selections = sources.map { source -> KeyboardLayout in
            var layout = accentedLayout()
            (layout.source, layout.selectedSource) = (sources[0], source)
            return layout
        }
        #expect(selections[0].matches(selections[1]))
        #expect(selections[0] != selections[1])
        #expect(!accentedLayout().matches(accentedLayout(keyboardType: 41)))
        #expect(!accentedLayout().matches(accentedLayout { data in data.append(0) }))
    }
}
