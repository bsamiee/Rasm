internal import AppKit
internal import Concurrency
internal import Foundation
internal import Keyboard
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShortcutSettings: View {
    @Environment(\.theme.spacing.xs) private var spacing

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
        }.formStyle(.grouped).task { await KeyboardLayout.inputSourceChanges(from: .asciiCapable).forEach { layout = $0 } }
    }

    private func row(_ command: Command, in inventory: CommandInventory) -> some View {
        let stated = shortcuts[command.id] ?? command.shortcuts
        return LabeledContent {
            HStack(spacing: spacing) {
                ForEach(stated.enumerated(), id: \.offset) { position, shortcut in recorder(of: command, at: position, holding: shortcut, in: inventory) }
                stated.isEmpty ? recorder(of: command, at: 0, holding: nil, in: inventory) : nil
                IconButton(LocalizedStringResource.restoreDefault, systemImage: "arrow.uturn.backward") { shortcuts[command.id] = nil }.disabled(shortcuts[command.id] == nil)
            }
        } label: {
            CommandLabel(command: command)
        }
    }

    private func recorder(of command: Command, at position: Int, holding held: CommandShortcut?, in inventory: CommandInventory) -> some View {
        let original = shortcuts[command.id] ?? command.shortcuts
        func edited(_ next: CommandShortcut?) -> [CommandShortcut]? {
            var current = shortcuts[command.id] ?? command.shortcuts
            let slot = min(position, current.count)..<min(position + 1, current.count)
            let isCurrent = original == current || current[slot].first == held && original.count { $0 == held } == 1 && current.count { $0 == held } == 1
            current.replaceSubrange(slot, with: next.map { [$0] } ?? [])
            return isCurrent ? current : nil
        }
        let recorded = Binding<CommandShortcut?>(get: { held }, set: { next, transaction in edited(next).map { $shortcuts.transaction(transaction)[dynamicMember: \.[command.id]].commit($0) } })
        return ShortcutRecorder(command.title, shortcut: recorded, layout: layout) { next in
            edited(next).map { edited in
                var proposed = shortcuts
                proposed[command.id] = edited
                return conflict(over: next, of: command, in: CommandInventory(catalog.flatMap(\.commands), shortcuts: proposed))
            } ?? .unavailable
        }.fieldValidation(conflict(over: held, of: command, in: inventory).fieldValidation)
    }

    private func conflict(over shortcut: CommandShortcut?, of command: Command, in inventory: CommandInventory) -> ShortcutRecorderValidation {
        let rivals = inventory.collisions.filter { $0.shortcut == shortcut?.chord && [$0.command, $0.blocked].contains(command.id) }.compactMap { collision in
            inventory[collision.command == command.id ? collision.blocked : collision.command]
        }
        return rivals.isEmpty ? .valid : .conflict(rivals.map { String(localized: $0.title) }.formatted(.list(type: .and)))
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
        switch (fields.contains(.key), fields.contains(.keyCodes)) {
        case (true, false):
            let key = try fields.decode(String.self, forKey: .key)
            switch key.first {
            case let character? where key.count == 1: self = .key(KeyEquivalent(character), modifiers: EventModifiers(rawValue: Int(bitPattern: stated)))
            default: throw DecodingError.dataCorruptedError(forKey: .key, in: fields, debugDescription: "A key is one character")
            }
        case (false, true):
            switch try PhysicalShortcut(keyCodes: fields.decode(Set<UInt16>.self, forKey: .keyCodes), modifiers: NSEvent.ModifierFlags(rawValue: stated)) {
            case let shortcut?: self = .physical(shortcut)
            case nil: throw DecodingError.dataCorruptedError(forKey: .keyCodes, in: fields, debugDescription: "A physical shortcut needs a key or a modifier, and names no modifier as a key")
            }
        default: throw DecodingError.dataCorruptedError(forKey: .key, in: fields, debugDescription: "Specify either a logical key or physical key codes")
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .keyboard(let shortcut):
            try fields.encode(String(shortcut.key.character), forKey: .key)
            try fields.encode(UInt(bitPattern: shortcut.modifiers.rawValue), forKey: .modifiers)
        case .physical(let shortcut):
            try fields.encode(shortcut.keyCodes.sorted(), forKey: .keyCodes)
            try fields.encode(shortcut.modifiers.rawValue, forKey: .modifiers)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var commandShortcuts: [Command.ID: [CommandShortcut]] = [:] }

extension CommandShortcut {
    @MainActor init?(_ chord: KeyChord, on layout: KeyboardLayout? = .current(from: .asciiCapable)) {
        let modifiers = EventModifiers(chord.modifiers)
        let key: KeyEquivalent? =
            switch chord.key {
            case .special(let special): ShortcutDisplayFormatter.equivalents.first { equivalent in equivalent.value == special }?.key
            case .character(let character): KeyEquivalent(character)
            case .code(let code) where Key.keypad.contains(code): nil
            case .code(let code):
                layout.flatMap { layout in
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
