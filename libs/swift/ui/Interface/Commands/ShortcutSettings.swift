internal import AppKit
internal import Concurrency
internal import Foundation
public import Keyboard
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShortcutSettings: View {
    @Environment(\.theme.symbols) private var symbols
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
                ForEach(0..<max(1, stated.count), id: \.self) { position in recorder(of: command, at: position, among: stated, in: inventory) }
                IconButton(Text(.restoreDefault), icon: .artwork(.symbol(symbols.undo))) { shortcuts[command.id] = nil }.disabled(shortcuts[command.id] == nil)
            }
        } label: {
            Text(command.title).labeled(with: command.icon)
        }
    }

    private func recorder(of command: Command, at position: Int, among original: [CommandShortcut], in inventory: CommandInventory) -> some View {
        let held = original.dropFirst(position).first
        func edited(_ next: CommandShortcut?) -> [CommandShortcut]? {
            var current = shortcuts[command.id] ?? command.shortcuts
            let slot = min(position, current.count)..<min(position + 1, current.count)
            let isCurrent = original == current || current[slot].first == held && original.count { $0 == held } == 1 && current.count { $0 == held } == 1
            current.replaceSubrange(slot, with: next.map { [$0] } ?? [])
            return isCurrent ? current : nil
        }
        let recorded = Binding<CommandShortcut?>(
            get: { held },
            set: { next, transaction in
                let stored = $shortcuts.transaction(transaction)[dynamicMember: \.[command.id]]
                stored.commit(edited(next) ?? stored.wrappedValue)
            })
        return ShortcutRecorder(
            command.title, shortcut: recorded, recording: .command(held, on: layout),
            validate: { next in
                edited(next).map { edited in
                    var proposed = shortcuts
                    proposed[command.id] = edited
                    return conflict(over: next, of: command, in: CommandInventory(catalog.flatMap(\.commands), shortcuts: proposed))
                } ?? .unavailable
            }
        ).fieldValidation(conflict(over: held, of: command, in: inventory).fieldValidation)
    }

    private func conflict(over shortcut: CommandShortcut?, of command: Command, in inventory: CommandInventory) -> ShortcutRecorderValidation {
        let rivals = inventory.collisions.compactMap { collision in
            collision.shortcut == shortcut?.chord && (collision.command == command.id || collision.blocked == command.id)
                ? inventory[collision.command == command.id ? collision.blocked : collision.command] : nil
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
        let (key, codes) = try (fields.decodeIfPresent(String.self, forKey: .key), fields.decodeIfPresent(Set<UInt16>.self, forKey: .keyCodes))
        let decoded: Self? =
            switch (key, codes) {
            case (let key?, nil) where key.count == 1: .key(KeyEquivalent(Character(key)), modifiers: EventModifiers(rawValue: Int(bitPattern: stated)))
            case (nil, let codes?): PhysicalShortcut(keyCodes: codes, modifiers: NSEvent.ModifierFlags(rawValue: stated)).map(Self.physical)
            case (.some, _), (nil, nil): nil
            }
        switch decoded {
        case let shortcut?: self = shortcut
        case nil: throw DecodingError.dataCorruptedError(forKey: .key, in: fields, debugDescription: "Specify one character, or key codes that hold a key or a modifier and name no modifier as a key")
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
    @MainActor public init?(_ chord: KeyChord, on layout: KeyboardLayout? = .current(from: .asciiCapable)) {
        let modifiers = EventModifiers(chord.modifiers)
        let key: KeyEquivalent? =
            switch chord.key {
            case .special(let special): ShortcutDisplayFormatter.equivalents.first { equivalent in equivalent.value == special }?.key
            case .character(let character): KeyEquivalent(character)
            case .code(let code) where Key.keypad.contains(code): nil
            case .code(let code):
                layout.flatMap { layout in
                    (layout.legend(for: code)?.lowercased()).flatMap { legend in legend.count == 1 ? legend.first : nil }.flatMap { key in
                        (try? KeyChord(.character(key), chord.modifiers).shortcut(on: [layout]).chord) == chord ? KeyEquivalent(key) : nil
                    }
                }
            }
        let logical = modifiers.modifiers == chord.modifiers ? key.map { Self.key($0, modifiers: modifiers) } : nil
        switch logical ?? (try? PhysicalShortcut(chord.shortcut())).map(Self.physical) {
        case let shortcut?: self = shortcut
        case nil: return nil
        }
    }
}
