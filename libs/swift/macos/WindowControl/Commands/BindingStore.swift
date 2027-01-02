internal import Algorithms
internal import CasePathsCore
internal import CoreGraphics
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

extension BindingLink<KeyChord> { func resolved(on layouts: [KeyboardLayout]) throws(KeyboardError) -> BindingLink<SystemShortcut> { try assigning(command, to: trigger.shortcut(on: layouts)) } }
extension BindingLink<SystemShortcut> {
    var requiresWindow: Bool { command.requiresTargetWindow(shiftHeld: trigger.flags.contains(.maskShift)) }

    var openedSlot: Int? { trigger.flags.subtracting(.maskAlphaShift).isEmpty ? nil : command[case: \.switcher.open] }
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

    func switcherMatch(for pressed: SystemShortcut, reversing: Set<Modifier>) -> (direct: BindingLink<SystemShortcut>?, opening: (link: BindingLink<SystemShortcut>, slot: Int)?) {
        let reversed = CGEventFlags(reversing)
        let direct = link(matching: pressed)
        let forward = reversed.isEmpty || !pressed.flags.isSuperset(of: reversed) ? nil : SystemShortcut(keyCode: pressed.keyCode, flags: pressed.flags.subtracting(reversed), functionHeld: true)
        return (direct, (direct ?? forward.flatMap(link(matching:))).flatMap { link in link.openedSlot.map { slot in (link, slot) } })
    }
}
