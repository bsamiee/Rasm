internal import AppKit
internal import Concurrency
internal import Foundation
internal import Keyboard
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShortcutSettings: View {
    @Environment(\.theme) private var theme
    @Binding private var shortcuts: [Command.ID: [CommandShortcut]]
    @State private var layout: KeyboardLayout?
    private let catalog: [CommandSection]

    public init(_ shortcuts: Binding<[Command.ID: [CommandShortcut]]>, of catalog: [CommandSection]) { (_shortcuts, self.catalog) = (shortcuts, catalog) }

    public var body: some View {
        let inventory = CommandInventory(catalog.flatMap(\.commands), shortcuts: shortcuts)
        Form {
            ForEach(catalog.enumerated(), id: \.offset) { _, section in
                Section {
                    ForEach(section.commands) { command in row(command, in: inventory) }
                } header: {
                    Text(section.title)
                }
            }
            Section { Button(LocalizedStringResource.restoreDefaults) { shortcuts = [:] }.disabled(shortcuts.isEmpty) }
        }.formStyle(.grouped).environment(\.shortcutLayout, layout).task { await KeyboardLayout.inputSourceChanges(from: .asciiCapable).forEach { layout = $0 } }
    }

    private func row(_ command: Command, in inventory: CommandInventory) -> some View {
        let stated = shortcuts[command.id] ?? command.shortcuts
        return LabeledContent {
            HStack(spacing: theme.spacing.xs) {
                ForEach(stated.enumerated(), id: \.offset) { position, shortcut in recorder(of: command, at: position, holding: shortcut, in: inventory) }
                stated.isEmpty ? recorder(of: command, at: 0, holding: nil, in: inventory) : nil
                Button(LocalizedStringResource.restoreDefault, systemImage: "arrow.uturn.backward") { shortcuts[command.id] = nil }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(
                    shortcuts[command.id] == nil)
            }
        } label: {
            CommandLabel(command: command)
        }
    }

    @ContentBuilder private func recorder(of command: Command, at position: Int, holding held: CommandShortcut?, in inventory: CommandInventory) -> some View {
        let conflicts = conflict(over: held, of: command, in: inventory).fieldValidation
        switch held {
        case .physical(let shortcut)?:
            let recorded = Binding<PhysicalShortcut?>(get: { shortcut }, set: { next, transaction in replace(held, of: command, at: position, with: next.map(CommandShortcut.physical), transaction) })
            ShortcutRecorder(command.title, shortcut: recorded) { proposed in conflict(proposing: .physical(proposed), for: held, of: command, at: position) }.fieldValidation(conflicts)
        case .keyboard?, nil:
            let recorded = Binding<KeyChord?>(
                get: { held?.keyChord }, set: { chord, transaction in replace(held, of: command, at: position, with: chord.flatMap { CommandShortcut($0) ?? held }, transaction) })
            ShortcutRecorder(command.title, shortcut: recorded) { chord in CommandShortcut(chord).map { conflict(proposing: $0, for: held, of: command, at: position) } ?? .unmapped }.fieldValidation(
                conflicts)
        }
    }

    // --- [ASSIGNMENTS]

    private func edited(_ held: CommandShortcut?, of command: Command, at position: Int, to next: CommandShortcut?) -> [CommandShortcut]? {
        var stated = shortcuts[command.id] ?? command.shortcuts
        let slot = min(position, stated.count)..<min(position + 1, stated.count)
        let isCurrent = stated[slot].first == held
        stated.replaceSubrange(slot, with: next.map { [$0] } ?? [])
        return isCurrent ? stated : shortcuts[command.id]
    }

    private func replace(_ held: CommandShortcut?, of command: Command, at position: Int, with next: CommandShortcut?, _ transaction: Transaction) {
        $shortcuts.transaction(transaction)[dynamicMember: \.[command.id]].commit(edited(held, of: command, at: position, to: next))
    }

    private func conflict(proposing next: CommandShortcut, for held: CommandShortcut?, of command: Command, at position: Int) -> ShortcutRecorderValidation {
        var proposed = shortcuts
        proposed[command.id] = edited(held, of: command, at: position, to: next)
        return conflict(over: next, of: command, in: CommandInventory(catalog.flatMap(\.commands), shortcuts: proposed))
    }

    private func conflict(over shortcut: CommandShortcut?, of command: Command, in inventory: CommandInventory) -> ShortcutRecorderValidation {
        let rivals = inventory.collisions.filter { $0.shortcut == shortcut?.chord && [$0.command, $0.blocked].contains(command.id) }.compactMap { collision in
            inventory[collision.command == command.id ? collision.blocked : collision.command]
        }
        return rivals.isEmpty ? .valid : .conflict(rivals.map { String(localized: $0.title) }.formatted(.list(type: .and)))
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
        default:
            switch try? PhysicalShortcut(chord.shortcut()) {
            case let shortcut?: self = .physical(shortcut)
            case nil: return nil
            }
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
