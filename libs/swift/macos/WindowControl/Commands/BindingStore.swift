internal import Algorithms
internal import Encoding
public import Foundation
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BindingLink<Trigger: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    public let trigger: Trigger
    public let command: WindowCommand
    public var id: UUID = UUID()
    public var sequenceOriginID: UUID? = nil
    public var allowsReservedShortcut: Bool = false

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trigger: fields.decode(forKey: .trigger), command: fields.decode(forKey: .command), id: fields.decode(forKey: .id), sequenceOriginID: fields.decode(forKey: .sequenceOriginID),
            allowsReservedShortcut: fields.decode(forKey: .allowsReservedShortcut, default: false))
    }

    func assigning<Key: Codable & Hashable & Sendable>(_ command: WindowCommand, to trigger: Key) -> BindingLink<Key> {
        BindingLink<Key>(trigger: trigger, command: command, id: id, sequenceOriginID: sequenceOriginID, allowsReservedShortcut: allowsReservedShortcut)
    }
}

extension BindingLink<KeyChord> {
    func resolved(on layouts: [KeyboardLayout]) throws(KeyboardError) -> BindingLink<SystemShortcut> {
        try assigning(command, to: trigger.shortcut(on: layouts))
    }
}

public struct BindingStore<Trigger: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let bindings: [BindingLink<Trigger>]

    public init(bindings: [BindingLink<Trigger>] = []) { self.bindings = bindings.uniqued(on: \.trigger) }

    public init(from decoder: any Decoder) throws(any Error) { self.init(bindings: try decoder.container(keyedBy: CodingKeys.self).decode(forKey: .bindings)) }

    public func adding(_ binding: BindingLink<Trigger>) -> Self { Self(bindings: bindings.filter { link in link.trigger != binding.trigger } + [binding]) }

    public func removing(id: UUID) -> Self { Self(bindings: bindings.filter { link in link.id != id }) }

    public func link(for trigger: Trigger) -> BindingLink<Trigger>? { bindings.first { link in link.trigger == trigger } }
}

extension BindingStore<SystemShortcut> {
    func link(matching pressed: SystemShortcut) -> BindingLink<SystemShortcut>? { bindings.first { link in link.trigger.matches(pressed) } }

    func switcher(openedBy pressed: SystemShortcut) -> (link: BindingLink<SystemShortcut>, slot: Int)? {
        let forward = SystemShortcut(keyCode: pressed.keyCode, modifiers: pressed.modifiers.subtracting([.shift]), capsLock: pressed.capsLock)
        return (link(matching: pressed) ?? (pressed.modifiers.contains(.shift) ? link(matching: forward) : nil)).flatMap { link in
            link.command.openedSlot.flatMap { slot in link.trigger.modifiers.isEmpty ? nil : (link, slot) }
        }
    }
}

extension BindingLink<SystemShortcut> { var requiresWindow: Bool { command.requiresTargetWindow(shiftHeld: trigger.modifiers.contains(.shift)) } }
