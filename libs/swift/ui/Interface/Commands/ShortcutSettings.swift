internal import AppKit
internal import Foundation
internal import Keyboard
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShortcutSettings: View {
    @Environment(\.theme) private var theme
    @Binding private var shortcuts: [Command.ID: [CommandShortcut]]
    private let catalog: [CommandSection]

    public init(_ shortcuts: Binding<[Command.ID: [CommandShortcut]]>, of catalog: [CommandSection]) { (_shortcuts, self.catalog) = (shortcuts, catalog) }

    public var body: some View {
        let inventory = CommandInventory(catalog.flatMap(\.commands), shortcuts: shortcuts)
        let owners = Dictionary(inventory.collisions.map { collision in (collision.blocked, collision.command) }, uniquingKeysWith: { first, _ in first })
        Form {
            ForEach(catalog.enumerated(), id: \.offset) { _, section in
                Section {
                    ForEach(section.commands) { command in row(command, in: inventory, owner: owners[command.id].flatMap { inventory[$0] }) }
                } header: {
                    Text(section.title)
                }
            }
            Section { Button(LocalizedStringResource.restoreDefaults) { shortcuts = [:] }.disabled(shortcuts.isEmpty) }
        }.formStyle(.grouped)
    }

    private func row(_ command: Command, in inventory: CommandInventory, owner: Command?) -> some View {
        let stated = shortcuts[command.id] ?? command.shortcuts
        let others = Array(stated.drop { shortcut in shortcut == stated.first && shortcut.keyChord != nil })
        let recorded = Binding<KeyChord?>(
            get: { stated.first?.keyChord },
            set: { @MainActor chord in shortcuts[command.id] = chord.map { chord -> [CommandShortcut] in CommandShortcut(chord).map { first in [first] + others } ?? stated } ?? others })
        return LabeledContent {
            HStack(spacing: theme.spacing.xs) {
                ForEach(others, id: \.self) { shortcut in ShortcutBadge(shortcut) }
                ShortcutRecorder(command.title, shortcut: recorded) { chord in
                    CommandShortcut(chord).flatMap(inventory.command(runBy:)).flatMap { other in other.id == command.id ? nil : ShortcutRecorderValidation.conflict(String(localized: other.title)) }
                        ?? .valid
                }.fieldValidation(owner.map { owner in ShortcutRecorderValidation.conflict(String(localized: owner.title)).fieldValidation } ?? .valid)
                Button(LocalizedStringResource.restoreDefault, systemImage: "arrow.uturn.backward") { shortcuts[command.id] = nil }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(
                    shortcuts[command.id] == nil)
            }
        } label: {
            CommandLabel(command: command)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var commandShortcuts: [Command.ID: [CommandShortcut]] = [:] }

extension CommandShortcut {
    fileprivate var keyChord: KeyChord? {
        switch self {
        case .keyboard(let shortcut): KeyChord(ShortcutDisplayFormatter.equivalents[shortcut.key].map(Key.special) ?? Key(shortcut.key.character), shortcut.modifiers.modifiers)
        case .physical(let shortcut): shortcut.systemShortcut?.chord
        }
    }

    @MainActor fileprivate init?(_ chord: KeyChord) {
        let modifiers = EventModifiers(chord.modifiers)
        let key: KeyEquivalent? =
            switch chord.key {
            case .special(let special): ShortcutDisplayFormatter.equivalents.first { equivalent in equivalent.value == special }?.key
            case .character(let character): KeyEquivalent(character)
            case .code(let code) where Key.keypad.contains(code): nil
            case .code(let code):
                KeyboardLayout.current(from: .asciiCapable).flatMap { layout in
                    let legend = layout.legend(for: code)?.lowercased()
                    return switch legend?.first {
                    case let key? where legend?.count == 1 && (try? KeyChord(.character(key), chord.modifiers).shortcut(on: [layout]).chord) == chord: KeyEquivalent(key)
                    default: nil
                    }
                }
            }
        switch key {
        case let key? where modifiers.modifiers == chord.modifiers: self = .key(key, modifiers: modifiers)
        default: do throws(KeyboardError) { self = .physical(try PhysicalShortcut(chord.shortcut())) } catch { return nil }
        }
    }
}

extension CommandShortcut: Codable {
    private enum CodingKeys: CodingKey {
        case key
        case keyCodes
        case modifiers
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let stated = try fields.decode(UInt.self, forKey: .modifiers)
        switch try fields.decodeIfPresent(String.self, forKey: .key) {
        case let text? where text.count == 1: self = .key(KeyEquivalent(Character(text)), modifiers: EventModifiers(rawValue: Int(truncatingIfNeeded: stated)))
        case .some: throw DecodingError.dataCorruptedError(forKey: .key, in: fields, debugDescription: "A key is one character")
        case nil:
            switch try PhysicalShortcut(keyCodes: fields.decode(Set<UInt16>.self, forKey: .keyCodes), modifiers: NSEvent.ModifierFlags(rawValue: stated)) {
            case let shortcut?: self = .physical(shortcut)
            case nil: throw DecodingError.dataCorruptedError(forKey: .keyCodes, in: fields, debugDescription: "A physical shortcut needs a key or a modifier, and names no modifier as a key")
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .keyboard(let shortcut):
            try fields.encode(String(shortcut.key.character), forKey: .key)
            try fields.encode(shortcut.modifiers.rawValue, forKey: .modifiers)
        case .physical(let shortcut):
            try fields.encode(shortcut.keyCodes.sorted(), forKey: .keyCodes)
            try fields.encode(shortcut.modifiers.rawValue, forKey: .modifiers)
        }
    }
}
